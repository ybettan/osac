#!/usr/bin/env bash
# Shared OSAC AgentlessNet VLAN development lab infrastructure.
#
# This file is a library sourced by vlan-e2e-agentless.sh,
# vlan-e2e-bmaas.sh, and vlan-e2e-caas.sh. It provides the shared
# configuration, helper functions, and the idempotent infrastructure stages:
#   1. Boot or reuse the SNO with cluster-tool.
#   2. Build and push runtime images when source inputs changed, or reuse tags.
#      AAP_IMAGE, OPERATOR_IMAGE, FULFILLMENT_IMAGE, and BMF_IMAGE can name
#      prebuilt images from any registry to test custom builds.
#   3. Install or upgrade OSAC with those custom images, BMF, and Ironic. The
#      AAP project is pinned to the upstream project when the runtime branch
#      leaves osac-aap untouched, and to the fork branch that carries the AAP
#      changes otherwise.
#   4. Deploy or reuse the Containerlab fabric, its trunks, and one reusable
#      virtual BareMetalHost.
#   5. Ensure the shared bootstrap ExternalIPPool, the single installation
#      tenant, and its default networking.
#
# Sourcing this file has no side effects beyond defining variables and
# functions. Call vlan_infra_init and vlan_infra_up (or
# vlan_infra_prepare_cleanup for --cleanup runs).

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AAP_DIR="${REPO_ROOT}/osac-aap"
INSTALLER_DIR="${REPO_ROOT}/osac-installer"
FABRIC_DIR="${REPO_ROOT}/tests/e2e/agentless_net/lab"
AAP_JOBS_HELPER="${FABRIC_DIR}/aap_jobs.py"
CONTAINERLAB_TOPOLOGY="${FABRIC_DIR}/agentless-net-lab.clab.yml"
CONTAINERLAB_INVENTORY="${FABRIC_DIR}/inventory.yml"
CONTAINERLAB_CONFIGURE_PLAYBOOK="${FABRIC_DIR}/configure_network.yml"
CONTAINERLAB_NAME="agentless-net-lab"
CONTAINERLAB_PREFIX="clab-${CONTAINERLAB_NAME}"
CONTAINERLAB_NET_NODE="${CONTAINERLAB_PREFIX}-net-node"
CONTAINERLAB_UPSTREAM_ROUTER="${CONTAINERLAB_PREFIX}-upstream-router"
CONTAINERLAB="${CONTAINERLAB:-containerlab}"
MGMT_CLONE_NAME="${MGMT_CLONE_NAME:-agentless-lab-mgmt}"
MGMT_VM_NAME="test-infra-cluster-${MGMT_CLONE_NAME}-master-0"
MGMT_LIBVIRT_NET="test-infra-net-${MGMT_CLONE_NAME}"
SNO_FLAVOR="${SNO_FLAVOR:-sno-4-22}"
SNO_IMAGE="${SNO_IMAGE:-quay.io/osac-project/cluster-flavors:sno-4-22}"
OSAC_PROFILE="${OSAC_PROFILE:-agentless-lab}"
PULL_SECRET="${PULL_SECRET:-${OSAC_PULL_SECRET_PATH:-${INSTALLER_DIR}/values/${OSAC_PROFILE}/pull-secret.json}}"
AAP_LICENSE_FILE="${AAP_LICENSE_FILE:-${INSTALLER_DIR}/values/${OSAC_PROFILE}/license.zip}"
OSAC_INSTALL_MODE="${OSAC_INSTALL_MODE:-auto}"
KUBECONFIG="${KUBECONFIG:-${HOME}/.kube/${MGMT_CLONE_NAME}.kubeconfig}"
export KUBECONFIG
CUMULUS_VERSION="${CUMULUS_VERSION:-}"
CUMULUS_VX_IMAGE="${CUMULUS_VX_IMAGE:-}"
CUMULUS_LAB_ADMIN_KEY="${CUMULUS_LAB_ADMIN_KEY:-${REPO_ROOT}/.artifacts/agentless-net-lab/admin_ed25519}"
CUMULUS_SSH_CONFIG_FILE="${REPO_ROOT}/.artifacts/agentless-net-lab/ssh_config"
CUMULUS_STARTUP_CONFIG=""
CUMULUS_ADMIN_PUBLIC_KEY_FILE=""
CUMULUS_ADMIN_NVUE_KEY_ID="osac-agentless-e2e-admin"
CUMULUS_IMAGE_ID=""
CUMULUS_IMAGE_PROVENANCE_FILE="${CUMULUS_IMAGE_PROVENANCE_FILE:-}"
VLAN_E2E_RUN_DIR="${VLAN_E2E_RUN_DIR:-}"

CONTAINER_TOOL="${CONTAINER_TOOL:-podman}"
# auto reuses images tagged for the latest commit outside this runner; true/false force reuse/build.
REUSE_PREBUILT_OSAC_IMAGES="${REUSE_PREBUILT_OSAC_IMAGES:-auto}"
# Verify reused images are pullable from their registry before deploying them.
VLAN_E2E_VERIFY_IMAGE_PULL="${VLAN_E2E_VERIFY_IMAGE_PULL:-true}"
# AAP clones its config-as-code project from Git. The upstream project is used
# when the runtime branch leaves osac-aap untouched; the contributor fork is
# used when the branch carries AAP changes that upstream cannot see.
AAP_UPSTREAM_GIT_URI="${AAP_UPSTREAM_GIT_URI:-https://github.com/osac-project/osac}"
AAP_FORK_GIT_URI="${AAP_FORK_GIT_URI:-https://github.com/ybettan/osac}"
CLIENT_IMAGE="${CLIENT_IMAGE:-busybox:1.36.1}"
VLAN_E2E_DEBUG="${VLAN_E2E_DEBUG:-false}"
VLAN_E2E_ARTIFACT_DIR="${VLAN_E2E_ARTIFACT_DIR:-}"
VLAN_E2E_TAKE_OWNERSHIP="${VLAN_E2E_TAKE_OWNERSHIP:-false}"
VLAN_E2E_REUSE_INFRA="${VLAN_E2E_REUSE_INFRA:-false}"
DHCP_CLIENT_PREFIX="${DHCP_CLIENT_PREFIX:-osac6752-$(date -u +%Y%m%d%H%M%S)}"
IMPLEMENTATION_BRANCH_NAME="${VLAN_E2E_RUNTIME_BRANCH:-e2e}"

BMAAS_HOST_PORTS_FILE="${BMAAS_HOST_PORTS_FILE:-${REPO_ROOT}/.artifacts/agentless-net-lab/host-ports.json}"
SUSHY_PORT="${SUSHY_PORT:-8000}"

# The CaaS runner installs a second lab-only profile: caas-ci plus an
# AgentlessNet overlay that enables provider networking, CaaS, and the guest
# ingress address range. The BMaaS/VMaaS defaults above stay unchanged.
VLAN_E2E_CAAS_LAB="${VLAN_E2E_CAAS_LAB:-true}"
CAAS_VALUES_FILE="${CAAS_VALUES_FILE:-${FABRIC_DIR}/agentless-lab-values.yaml}"
CAAS_WORKER_INSTANCE_TYPE="${CAAS_WORKER_INSTANCE_TYPE:-ci-worker-bm}"
# Optional run-scoped values file (0600) written by the CaaS runner for DNS
# settings and credentials that must not live in Git.
VLAN_E2E_EXTRA_VALUES_FILE="${VLAN_E2E_EXTRA_VALUES_FILE:-}"
CAAS_ASSISTED_EDGE_STATE_DIR="${CAAS_ASSISTED_EDGE_STATE_DIR:-${REPO_ROOT}/.artifacts/agentless-net-lab/caas-assisted-edge}"
CAAS_ASSISTED_EDGE_LISTEN_ADDRESS="${CAAS_ASSISTED_EDGE_LISTEN_ADDRESS:-192.0.2.2}"
CAAS_ASSISTED_EDGE_PORT="${CAAS_ASSISTED_EDGE_PORT:-443}"
CAAS_TENANT_DNS_PORT="${CAAS_TENANT_DNS_PORT:-5353}"
CAAS_TENANT_DHCP_CONFIG_ROOT="${CAAS_TENANT_DHCP_CONFIG_ROOT:-/etc/agentless-net/dhcp}"
CAAS_TENANT_API_PROXY_PORT="${CAAS_TENANT_API_PROXY_PORT:-16443}"
CAAS_TENANT_API_PROXY_SCRIPT="/etc/agentless-net/caas-tenant-api-proxy.py"
CAAS_TENANT_API_PROXY_CONFIG="/etc/agentless-net/caas-tenant-api-proxy.json"
CAAS_TENANT_API_PROXY_PID_FILE="/run/osac-caas-tenant-api-proxy.pid"
CAAS_PREFLIGHT_CLIENT_MTU="${CAAS_PREFLIGHT_CLIENT_MTU:-1500}"
CAAS_PREFLIGHT_PROBE_STATE_FILE=""

# Dedicated non-routed administration network for AAP/provider SSH to the
# switches and network node. It is intentionally independent of the hub's
# primary cluster network and of the data-plane fabric.
ADMIN_NETWORK="${ADMIN_NETWORK:-agentless-lab-admin}"
ADMIN_BRIDGE="${ADMIN_BRIDGE:-br-osac-admin}"
ADMIN_LIBVIRT_NET="${ADMIN_LIBVIRT_NET:-test-infra-admin-${MGMT_CLONE_NAME}}"
ADMIN_SUBNET="${ADMIN_SUBNET:-192.168.188.0/24}"
ADMIN_GATEWAY="${ADMIN_GATEWAY:-192.168.188.1}"
ADMIN_PREFIX="${ADMIN_PREFIX:-192.168.188}"
ADMIN_HUB_ADDRESS="${ADMIN_HUB_ADDRESS:-192.168.188.10}"
ADMIN_HUB_MAC="${ADMIN_HUB_MAC:-52:54:00:ad:00:10}"
ADMIN_HUB_INTERFACE=""
ADMIN_SWITCH_ONE_ADDRESS="${ADMIN_SWITCH_ONE_ADDRESS:-${ADMIN_PREFIX}.11}"
ADMIN_SWITCH_TWO_ADDRESS="${ADMIN_SWITCH_TWO_ADDRESS:-${ADMIN_PREFIX}.12}"
ADMIN_NETNODE_ADDRESS="${ADMIN_NETNODE_ADDRESS:-${ADMIN_PREFIX}.30}"
ADMIN_NETNODE_SSH_PORT="${ADMIN_NETNODE_SSH_PORT:-2222}"
SECONDARY_LIBVIRT_NET="${SECONDARY_LIBVIRT_NET:-test-infra-secondary-network-${MGMT_CLONE_NAME}}"
HUB_PRIMARY_ADDRESS="${HUB_PRIMARY_ADDRESS:-192.168.162.10}"
HUB_HOST_ADDRESS="${HUB_HOST_ADDRESS:-192.168.162.2}"
HUB_FABRIC_GATEWAY="${HUB_FABRIC_GATEWAY:-192.168.162.1}"

# Dedicated fabric-facing path. The management network remains br-agentles;
# the fabric default VLAN is attached to the hub through this L2-only host
# bridge and leaf-1 swp4. These addresses deliberately stay outside the tenant
# address plan, the AgentlessNet transit pool, and the ExternalIP pool.
FABRIC_BRIDGE="${FABRIC_BRIDGE:-br-osac-fabric}"
FABRIC_BRIDGE_OWNER_ALIAS="${FABRIC_BRIDGE_OWNER_ALIAS:-osac-agentless-fabric}"
FABRIC_HUB_HOST_LINK="${FABRIC_HUB_HOST_LINK:-leaf1-swp4}"
FABRIC_HUB_SWITCH="${FABRIC_HUB_SWITCH:-${CONTAINERLAB_PREFIX}-leaf-1}"
FABRIC_HUB_SWITCH_PORT="${FABRIC_HUB_SWITCH_PORT:-swp4}"
FABRIC_SUBNET="${FABRIC_SUBNET:-192.168.184.0/24}"
FABRIC_HUB_ADDRESS="${FABRIC_HUB_ADDRESS:-192.168.184.10}"
FABRIC_NETNODE_ADDRESS="${FABRIC_NETNODE_ADDRESS:-192.168.184.2}"
FABRIC_HUB_MAC="${FABRIC_HUB_MAC:-52:54:00:fa:00:10}"
FABRIC_METALLB_RANGE="${FABRIC_METALLB_RANGE:-192.168.184.240-192.168.184.250}"
FABRIC_HUB_INTERFACE=""
BMAAS_FRESH_HOST_MAC="${BMAAS_FRESH_HOST_MAC:-52:54:00:bb:cc:03}"
BMAAS_LEGACY_FABRIC_MAC="${BMAAS_LEGACY_FABRIC_MAC:-52:54:00:ba:aa:01}"
BMAAS_VM_DISK_SIZE="${BMAAS_VM_DISK_SIZE:-150G}"
FABRIC_DNS_SERVER="${FABRIC_DNS_SERVER:-${FABRIC_NETNODE_ADDRESS}}"
FABRIC_PROVISIONING_DHCP_RANGE="${FABRIC_PROVISIONING_DHCP_RANGE:-192.168.184.20,192.168.184.239}"
FABRIC_DNS_PID_FILE="/run/osac-fabric-dnsmasq.pid"
FABRIC_DNS_LOG_FILE="/run/osac-fabric-dnsmasq.log"
FABRIC_DNS_LEASE_FILE="/run/osac-fabric-dhcp.leases"
FABRIC_DNSMASQ_OWNER="# OSAC AgentlessNet fabric default VLAN DNS/DHCP"
FABRIC_EXTERNAL_SUBNETS=(10.200.0.0/16 198.18.0.0/24 192.0.2.0/24)
LAB_EDGE_NETWORK="${LAB_EDGE_NETWORK:-agentless-lab-edge}"
LAB_EDGE_SUBNET="${LAB_EDGE_SUBNET:-192.168.186.0/24}"
LAB_EDGE_GATEWAY="${LAB_EDGE_GATEWAY:-192.168.186.1}"
LAB_EDGE_ROUTER_ADDRESS="${LAB_EDGE_ROUTER_ADDRESS:-192.168.186.40}"
LAB_EDGE_ROUTER_INTERFACE="${LAB_EDGE_ROUTER_INTERFACE:-eth2}"
LAB_EDGE_BRIDGE="${LAB_EDGE_BRIDGE:-br-lab-edge}"
LAB_EDGE_NAT_MARK="${LAB_EDGE_NAT_MARK:-0x9167}"
MGMT_NODE_NAME=""

resolve_runtime_source() {
    local repo="$1" implementation_branch="$2" source_commit
    source_commit="$(git -C "$repo" rev-parse --verify \
        "refs/heads/${implementation_branch}^{commit}" 2>/dev/null)" || return 1
    git -C "$repo" merge-base --is-ancestor "$source_commit" HEAD || return 1
    local source_branch="$implementation_branch"
    printf '%s\n%s\n' "$source_branch" "$source_commit"
}

assert_runtime_source_clean() {
    local repo="$1" source_commit="$2" runtime_path="$3"
    local -a pathspecs=("$runtime_path")
    if [[ "$runtime_path" == osac-installer ]]; then
        # The lab overlay is E2E configuration consumed by Helm; runtime images
        # and the installer chart still come from the pinned implementation.
        pathspecs+=(":(exclude)osac-installer/values/agentless-net-stub.yaml")
        if [[ "${VLAN_E2E_REUSE_INFRA:-false}" == true ]]; then
            # Reusing the shared lab infrastructure can need a local repair to
            # its Keycloak pull-secret RBAC. The OSAC release itself still
            # comes from the pinned installer chart.
            pathspecs+=(":(exclude)osac-installer/charts/osac-infra/templates/keycloak/resources.yaml")
            pathspecs+=(":(exclude)osac-installer/scripts/test-service-account-idp-render.py")
        fi
    fi
    if ! git -C "$repo" diff --quiet "$source_commit" HEAD -- "${pathspecs[@]}"; then
        printf 'production source under %s differs from the selected runtime branch\n' \
            "$runtime_path" >&2
        return 1
    fi
    if [[ -n "$(git -C "$repo" ls-files --others --exclude-standard -- "${pathspecs[@]}")" ]]; then
        printf 'untracked production source exists under %s\n' "$runtime_path" >&2
        return 1
    fi
    if ! git -C "$repo" diff --quiet HEAD -- "${pathspecs[@]}" \
        || ! git -C "$repo" diff --cached --quiet HEAD -- "${pathspecs[@]}"; then
        printf 'production source under %s has uncommitted changes\n' "$runtime_path" >&2
        return 1
    fi
}

aap_source_differs_from() {
    local repo="$1" base_commit="$2" source_commit="$3"
    ! git -C "$repo" diff --quiet "$base_commit" "$source_commit" -- osac-aap
}

# Normalize HTTPS and SSH Git URLs to host/path so remotes can be identified by
# URL instead of by their local name.
normalize_git_uri() {
    local uri="$1"
    uri="${uri%.git}"
    uri="${uri#ssh://}"
    uri="${uri#https://}"
    uri="${uri#http://}"
    uri="${uri#git://}"
    uri="${uri#git@}"
    uri="${uri/://}"
    printf '%s\n' "$uri"
}

# Resolve the commit of the upstream project's default branch. AAP can only
# clone revisions that exist on the remote it is pointed at, so the runner pins
# the AAP project to this base when the runtime branch has no AAP changes.
resolve_aap_main_base() {
    local repo="$1" remote url target
    target="$(normalize_git_uri "$AAP_UPSTREAM_GIT_URI")"
    while IFS= read -r remote; do
        [[ -n "$remote" ]] || continue
        url="$(git -C "$repo" remote get-url "$remote" 2>/dev/null)" || continue
        [[ "$(normalize_git_uri "$url")" == "$target" ]] || continue
        if git -C "$repo" rev-parse --verify "refs/remotes/${remote}/main^{commit}" >/dev/null 2>&1; then
            git -C "$repo" rev-parse "refs/remotes/${remote}/main^{commit}"
            return 0
        fi
    done < <(git -C "$repo" remote)
    local ref
    for ref in refs/heads/main refs/remotes/origin/main; do
        if git -C "$repo" rev-parse --verify "${ref}^{commit}" >/dev/null 2>&1; then
            git -C "$repo" rev-parse "${ref}^{commit}"
            return 0
        fi
    done
    return 1
}

OSAC_NAMESPACE="${OSAC_NAMESPACE:-agentless-lab}"
OSAC_TENANT="${OSAC_TENANT:-agentless-lab}"
OSAC_SERVICE_ACCOUNT="${OSAC_SERVICE_ACCOUNT:-osac-operator}"
OSAC_BMAAS_NAMESPACE="${OSAC_BMAAS_NAMESPACE:-osac-baremetalinstance}"
NETWORKING_NAMESPACE="${OSAC_NETWORKING_NAMESPACE:-${OSAC_NAMESPACE}}"
AGENTLESS_NET_STATE_FILE="${AGENTLESS_NET_STATE_FILE:-/etc/osac/agentless_network_state_agentless_lab.sqlite3}"
LEGACY_AGENTLESS_NET_STATE_FILE="/etc/osac/agentless_network_state.sqlite3"
LEGACY_AGENTLESS_STATE_CAPTURED=false
LEGACY_AGENTLESS_STATE_PRESENT=false
LEGACY_AGENTLESS_STATE_SHA256=""
AGENTLESS_NET_HOST=""
AGENTLESS_NET_USER=""
MGMT_BRIDGE=""
MGMT_PREFIX=""
MGMT_CIDR=""
MGMT_GW=""
MGMT_DHCP_RANGES=""
HUB_PRIMARY_BRIDGE=""
HUB_PRIMARY_PREFIX=""
HUB_PRIMARY_CIDR=""
HUB_PRIMARY_GW=""
HUB_PRIMARY_DHCP_RANGES=""
AAP_NETWORKING_SECRET="network-fulfillment-ig"
AAP_EXECUTION_ENVIRONMENT_NAME="${AAP_EXECUTION_ENVIRONMENT_NAME:-osac-ee}"
AAP_JOB_TIMEOUT="${AAP_JOB_TIMEOUT:-1800}"
AAP_JOB_RESULT_SEQUENCE=0
AAP_SSH_KEY_SECRET_KEY="AGENTLESS_NET_SSH_PRIVATE_KEY"
AAP_SSH_KEY_SECRET_ANNOTATION="osac.openshift.io/agentless-vn-ssh"
VIRTUAL_NETWORK_NAME_INPUT="${VIRTUAL_NETWORK_NAME:-}"
VIRTUAL_NETWORK_NAME="${VIRTUAL_NETWORK_NAME:-agentless-smoke-vn-$(date -u +%Y%m%d%H%M%S)}"
PEER_VIRTUAL_NETWORK_NAME="${PEER_VIRTUAL_NETWORK_NAME:-${VIRTUAL_NETWORK_NAME}-peer}"
VIRTUAL_NETWORK_IPV4_CIDR="${VIRTUAL_NETWORK_IPV4_CIDR:-10.250.0.0/16}"
SUBNET_ONE_NAME="${SUBNET_ONE_NAME:-${VIRTUAL_NETWORK_NAME}-subnet-a}"
SUBNET_TWO_NAME="${SUBNET_TWO_NAME:-${VIRTUAL_NETWORK_NAME}-subnet-b}"
SUBNET_THREE_NAME="${SUBNET_THREE_NAME:-${VIRTUAL_NETWORK_NAME}-subnet-26}"
EXTERNAL_IP_ATTACHMENT_SUBNET_NAME="${VIRTUAL_NETWORK_NAME}-eip-subnet"
EXTERNAL_IP_ATTACHMENT_SUBNET_CIDR="${OSAC_EIA_SUBNET_IPV4_CIDR:-}"
SUBNET_ONE_IPV4_CIDR_EXPLICIT=false
SUBNET_TWO_IPV4_CIDR_EXPLICIT=false
if [[ -n "${SUBNET_ONE_IPV4_CIDR:-}" ]]; then
    SUBNET_ONE_IPV4_CIDR_EXPLICIT=true
fi
if [[ -n "${SUBNET_TWO_IPV4_CIDR:-}" ]]; then
    SUBNET_TWO_IPV4_CIDR_EXPLICIT=true
fi
SUBNET_ONE_IPV4_CIDR="${SUBNET_ONE_IPV4_CIDR:-}"
SUBNET_TWO_IPV4_CIDR="${SUBNET_TWO_IPV4_CIDR:-}"
SUBNET_THREE_IPV4_CIDR="${SUBNET_THREE_IPV4_CIDR:-}"
EXTERNAL_IP_POOL_CIDR_EXPLICIT=false
if [[ -n "${EXTERNAL_IP_POOL_CIDR:-}" ]]; then
    EXTERNAL_IP_POOL_CIDR_EXPLICIT=true
fi
EXTERNAL_IP_POOL_NAME="agentless-e2e-pool-$(date -u +%Y%m%d%H%M%S)-$$"
EXTERNAL_IP_POOL_CIDR="${EXTERNAL_IP_POOL_CIDR:-198.51.100.0/24}"
EXTERNAL_IP_POOL_CIDR_RESOLVED=false
BOOTSTRAP_EXTERNAL_IP_POOL_NAME="${AGENTLESS_NET_BOOTSTRAP_POOL_NAME:-agentless-network-bootstrap}"
BOOTSTRAP_EXTERNAL_IP_POOL_ID=""
BOOTSTRAP_EXTERNAL_IP_POOL_CIDR=""
BOOTSTRAP_EXTERNAL_IP_POOL_UID=""
EXTERNAL_IP_POOL_ALLOW_ALLOCATED=false
EXTERNAL_IP_PREFIX="agentless-eip-$(date -u +%Y%m%d%H%M%S)-$$"
EXTERNAL_IP_ONE_NAME="${EXTERNAL_IP_PREFIX}-a"
EXTERNAL_IP_TWO_NAME="${EXTERNAL_IP_PREFIX}-b"
EXTERNAL_IP_ATTACHMENT_PREFIX="agentless-eip-attach-$(date -u +%Y%m%d%H%M%S)-$$"
EXTERNAL_IP_ATTACHMENT_ONE_NAME="${EXTERNAL_IP_ATTACHMENT_PREFIX}-a"
EXTERNAL_IP_ATTACHMENT_TWO_NAME="${EXTERNAL_IP_ATTACHMENT_PREFIX}-b"
NAT_GATEWAY_PREFIX="agentless-natgw-$(date -u +%Y%m%d%H%M%S)-$$"
NAT_GATEWAY_ONE_NAME="${NAT_GATEWAY_PREFIX}-a"
NAT_GATEWAY_TWO_NAME="${NAT_GATEWAY_PREFIX}-b"
NAT_GATEWAY_SUBNET_ONE_NAME="${VIRTUAL_NETWORK_NAME}-natgw-subnet-a"
NAT_GATEWAY_SUBNET_TWO_NAME="${VIRTUAL_NETWORK_NAME}-natgw-subnet-b"
NAT_GATEWAY_PEER_SUBNET_NAME="${PEER_VIRTUAL_NETWORK_NAME}-natgw-subnet-a"
NAT_GATEWAY_SUBNET_ONE_CIDR=""
NAT_GATEWAY_SUBNET_TWO_CIDR=""
NAT_GATEWAY_ONE_ID=""
NAT_GATEWAY_TWO_ID=""
NAT_GATEWAY_ONE_UID=""
NAT_GATEWAY_TWO_UID=""
NAT_GATEWAY_ONE_ADDRESS=""
NAT_GATEWAY_TWO_ADDRESS=""
NAT_GATEWAY_ONE_SUBNET_ID=""
NAT_GATEWAY_ONE_SUBNET_UID=""
NAT_GATEWAY_TWO_SUBNET_ID=""
NAT_GATEWAY_TWO_SUBNET_UID=""
NAT_GATEWAY_ONE_INITIAL_STATE=""
NAT_GATEWAY_TWO_INITIAL_STATE=""
LAST_NAT_GATEWAY_JOB_ID=""
LAST_NAT_GATEWAY_STATE=""
LAST_NAT_GATEWAY_CLEANUP_JOB_ID=""
EXTERNAL_IP_SYNTHETIC_CLIENT="a1"
EXTERNAL_IP_SYNTHETIC_TARGET_NAME="vlan-e2e-synthetic-dhcp-target"
EXTERNAL_IP_SYNTHETIC_TARGET_ID=""
EXTERNAL_IP_SYNTHETIC_TARGET_UID=""
EXTERNAL_IP_SYNTHETIC_TARGET_IP=""
EXTERNAL_IP_RESPONSE_PORT="${OSAC_EIA_RESPONSE_PORT:-18080}"
EXTERNAL_IP_RESPONSE_TOKEN=""
EXTERNAL_IP_CLIENT_ROUTE_GATEWAY=""
EXTERNAL_IP_UPLINK_INTERFACE="eth2"
EXTERNAL_IP_CLIENT_ROUTE_INTERFACE="eth1"
EXTERNAL_IP_TEST_LINK_NODE_ADDRESS="192.0.2.1"
EXTERNAL_IP_TEST_LINK_CLIENT_ADDRESS="192.0.2.2"
EXTERNAL_IP_CLIENT_ROUTE_ADDRESSES=()
NAT_GATEWAY_RESPONSE_PORT="${OSAC_NAT_GATEWAY_RESPONSE_PORT:-18081}"
NAT_GATEWAY_RESPONSE_TOKEN=""
NAT_GATEWAY_ENDPOINT_CONTAINER=""
NAT_GATEWAY_ENDPOINT_CREATED_BY_RUN=false
NAT_GATEWAY_UPLINK_CHANGED_BY_RUN=false
NAT_GATEWAY_UPLINK_BACKUP=""
NAT_GATEWAY_UPLINK_EXPECTED=""
NAT_GATEWAY_UPLINK_OWNER=""
NAT_GATEWAY_UPLINK_OWNER_ANNOTATION="osac.openshift.io/vlan-e2e-natgw-uplink-owner"
NAT_GATEWAY_UPLINK_BACKUP_ANNOTATION="osac.openshift.io/vlan-e2e-natgw-uplink-original"
CLEANUP_EIP_ADDRESSES=()

CLI_BIN="${OSAC_CLI_BIN:-}"
CLI_CONFIG_DIR="${OSAC_CLI_CONFIG_DIR:-}"
CLI_CA_FILE=""
AAP_API_CA_FILE=""
TEMP_DIR=""
GENERATED_CLI_BIN=false
GENERATED_CLI_CONFIG=false
CREATED_IDS=()
CREATED_SUBNET_IDS=()
CREATED_EXTERNAL_IP_IDS=()
CREATED_EXTERNAL_IP_ATTACHMENT_IDS=()
CREATED_NAT_GATEWAY_IDS=()
CREATED_NAT_GATEWAY_UIDS=()
CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_IDS=()
CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_UIDS=()
CREATED_BARE_METAL_INSTANCE_IDS=()
CLEANUP_VN_UIDS=()
CLEANUP_SUBNET_UIDS=()
CLEANUP_ATTACHMENT_UIDS=()
CLEANUP_ATTACHMENT_IDS=()
CLEANUP_NAT_GATEWAY_IDS=()
CLEANUP_NAT_GATEWAY_UIDS=()
CLEANUP_SYNTHETIC_ATTACHMENT_UIDS=()
CLEANUP_SYNTHETIC_ATTACHMENT_IDS=()
CLEANUP_BMI_IDS=()
CLEANUP_BMI_UIDS=()
CLEANUP_POOL_UIDS=()
CLEANUP_POOL_IDS=()
CLEANUP_POOL_CIDRS=()
CLEANUP_POOL_EIP_IDS_JSON=()
CLEANUP_POOL_INITIAL_ENTRIES=()
CLEANUP_EIP_UIDS=()
CLEANUP_EIP_IDS=()
CLEANUP_PENDING_POOL_IDS=()
CLEANUP_STATE_FILE=""
CLEANUP_DISCOVERY_COMPLETE=false
CLEANUP_CLIENTS_COMPLETE=true
STALE_RECOVERY_DIRS=()
EXTERNAL_IP_POOL_ID=""
EXTERNAL_IP_POOL_API_ID=""
EXTERNAL_IP_POOL_INITIAL_ENTRY=""
EXTERNAL_IP_POOL_CREATE_AAP_JOB_ID=""
EXTERNAL_IP_POOL_DELETE_AAP_JOB_ID=""
EXTERNAL_IP_POOL_PENDING_CLEANUP=false
EXTERNAL_IP_POOL_INITIAL_ALLOCATED=0
EXTERNAL_IP_POOL_INITIAL_AVAILABLE=0
BASELINE_STATE_FILE=""
CURRENT_STATE_FILE=""
SWITCH_MANIFEST_FILE=""
SSH_PRIVATE_KEY_FILE=""
SSH_PUBLIC_KEY_FILE=""
SSH_KEY_CREATED_BY_RUN=false
SSH_KEY_EXPECTED_BASE64=""
SSH_KEY_ORIGINAL_ANNOTATION=""
SSH_PUBLIC_KEY_INSTALLED_BY_RUN=false
SSH_AUTHORIZED_KEYS_EXISTED=false
CONTAINERLAB_ACCESS_CONFIGURED=false
NETNODE_DOCKER_BRIDGE_ATTACHED_BY_RUN=false
NETNODE_SUDOERS_CREATED_BY_RUN=false
NETNODE_SSHD_CREATED_BY_RUN=false
SWITCH_ACCESS_CONFIGURED=false
RUN_DIR_CREATED=false
RUN_STARTED_AT_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
PROVIDER_NVUE_KEY_ID="osac_e2e_$(date -u +%s)_$$"
CUMULUS_SSH_CONFIG_CREATED_BY_RUN=false
CURRENT_STAGE="startup"
SUPERVISOR_CONFIG_CREATED_BY_RUN=false
SUPERVISOR_DAEMON_STARTED_BY_RUN=false
SWITCH_VLAN_SNAPSHOT_FILE=""
CLIENT_EXPECTED_LEASES_FILE=""
DHCP_CLIENT_HELPER=""
DHCP_CLIENT_HOOK=""
DHCP_CLIENT_CONTAINERS=()
DHCP_CLIENT_HOST_LINKS=()
DEBUG_CAPTURE_PID_FILES=()
DEBUG_CAPTURE_LAUNCH_PIDS=()
DEBUG_ARTIFACT_DIR=""
DEBUG_ARTIFACT_DIR_GENERATED=false
declare -A SWITCH_NVUE_KEY_INSTALLED_BY_RUN=()
declare -A SWITCH_SUDOERS_CREATED_BY_RUN=()
declare -A CLIENT_BMI_API_ID=()
declare -A CLIENT_ATTACHMENT_UID=()
declare -A CLIENT_ATTACHMENT_ACTIVE=()
declare -A CLIENT_ATTACHMENT_PENDING=()
declare -A CLIENT_ATTACHMENT_SUBNET=()
declare -A CLIENT_PRESERVED_MAC=()
INVENTORY_CONFIGMAP_CHANGED_BY_RUN=false
INVENTORY_CONFIGMAP_BACKUP=""
INVENTORY_CONFIGMAP_EXPECTED=""
PRESERVE_E2E_RECOVERY_ARTIFACTS=false
PREEXISTING_PROVIDER_CLEANUP_PENDING=false
AAP_API_ROUTE=""
UPGRADE_VALUES_FILE=""

info() { printf '==> %s\n' "$*"; }
step() {
    CURRENT_STAGE="$*"
    printf '\n========================\n%s\n=============================\n' "$*"
}
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"; }

netnode() {
    docker exec "$CONTAINERLAB_NET_NODE" "$@"
}

label_selector() { printf 'osac.openshift.io/virtualnetwork-uuid=%s' "$1"; }
subnet_label_selector() { printf 'osac.openshift.io/subnet-uuid=%s' "$1"; }
external_ip_pool_label_selector() { printf 'osac.openshift.io/externalippool-uuid=%s' "$1"; }
external_ip_label_selector() { printf 'osac.openshift.io/externalip-uuid=%s' "$1"; }
external_ip_attachment_label_selector() { printf 'osac.openshift.io/externalipattachment-uuid=%s' "$1"; }
nat_gateway_label_selector() { printf 'osac.openshift.io/natgateway-uuid=%s' "$1"; }
baremetal_instance_label_selector() { printf 'osac.openshift.io/baremetalinstance-uuid=%s' "$1"; }

assert_provider_schema_v1() {
    python3 - "$AAP_DIR/collections/ansible_collections/osac/templates/plugins/module_utils/agentless_net_state.py" <<'PY'
import ast
import pathlib
import sys

source = pathlib.Path(sys.argv[1])
try:
    tree = ast.parse(source.read_text(encoding="utf-8"))
except (OSError, SyntaxError) as error:
    raise SystemExit(f"could not read the AgentlessNet state source: {error}") from error

versions = []
contracts = []
for node in tree.body:
    if not isinstance(node, ast.Assign):
        continue
    if any(isinstance(target, ast.Name) and target.id == "SCHEMA_VERSION" for target in node.targets):
        try:
            versions.append(ast.literal_eval(node.value))
        except (TypeError, ValueError) as error:
            raise SystemExit("AgentlessNet SCHEMA_VERSION must be a literal integer") from error
    if any(isinstance(target, ast.Name) and target.id == "STATE_CONTRACT" for target in node.targets):
        try:
            contracts.append(ast.literal_eval(node.value))
        except (TypeError, ValueError) as error:
            raise SystemExit("AgentlessNet STATE_CONTRACT must be a literal string") from error

if versions != [1] or contracts != ["network-manager-api-id-v1"]:
    raise SystemExit(
        f"AgentlessNet state must use the API-ID schema-v1 contract; "
        f"found versions={versions!r}, contracts={contracts!r}"
    )
PY
}

capture_legacy_provider_state() {
    local checksum
    [[ "$AGENTLESS_NET_STATE_FILE" != "$LEGACY_AGENTLESS_NET_STATE_FILE" ]] \
        || die "AGENTLESS_NET_STATE_FILE must not use the legacy UID-owned database path"
    if docker exec "$CONTAINERLAB_NET_NODE" test -f "$LEGACY_AGENTLESS_NET_STATE_FILE"; then
        checksum="$(docker exec "$CONTAINERLAB_NET_NODE" sha256sum "$LEGACY_AGENTLESS_NET_STATE_FILE")" \
            || die "Could not fingerprint the legacy AgentlessNet database"
        LEGACY_AGENTLESS_STATE_PRESENT=true
        LEGACY_AGENTLESS_STATE_SHA256="${checksum%% *}"
    else
        LEGACY_AGENTLESS_STATE_PRESENT=false
        LEGACY_AGENTLESS_STATE_SHA256=""
    fi
    LEGACY_AGENTLESS_STATE_CAPTURED=true
}

assert_legacy_provider_state_unchanged() {
    [[ "$LEGACY_AGENTLESS_STATE_CAPTURED" == true ]] || return 0
    if [[ "$LEGACY_AGENTLESS_STATE_PRESENT" == true ]]; then
        local checksum
        docker exec "$CONTAINERLAB_NET_NODE" test -f "$LEGACY_AGENTLESS_NET_STATE_FILE" \
            || { printf 'The pre-existing legacy AgentlessNet database disappeared\n' >&2; return 1; }
        checksum="$(docker exec "$CONTAINERLAB_NET_NODE" sha256sum "$LEGACY_AGENTLESS_NET_STATE_FILE")" \
            || { printf 'Could not recheck the legacy AgentlessNet database\n' >&2; return 1; }
        [[ "${checksum%% *}" == "$LEGACY_AGENTLESS_STATE_SHA256" ]] \
            || { printf 'The pre-existing legacy AgentlessNet database changed during the E2E run\n' >&2; return 1; }
    else
        ! docker exec "$CONTAINERLAB_NET_NODE" test -e "$LEGACY_AGENTLESS_NET_STATE_FILE" \
            || { printf 'The E2E run created the legacy AgentlessNet database\n' >&2; return 1; }
    fi
}

ensure_admin_network_defined() {
    local xml network_active bridge admin_xml
    if ! virsh net-info "$ADMIN_LIBVIRT_NET" >/dev/null 2>&1; then
        xml="$(mktemp "${TMPDIR:-/tmp}/osac-admin-network.XXXXXX")"
        cat >"$xml" <<EOF
<network>
  <name>${ADMIN_LIBVIRT_NET}</name>
  <bridge name='${ADMIN_BRIDGE}' stp='on' delay='0'/>
  <ip family='ipv4' address='${ADMIN_GATEWAY}' prefix='${ADMIN_SUBNET#*/}'/>
  <dns enable='no'/>
</network>
EOF
        if ! virsh net-define "$xml" >/dev/null; then
            rm -f "$xml"
            die "Could not define the isolated administration network ${ADMIN_LIBVIRT_NET}"
        fi
        rm -f "$xml"
    fi
    network_active="$(virsh net-info "$ADMIN_LIBVIRT_NET" | awk '/^Active:/{print $2}')" \
        || die "Could not inspect the administration network ${ADMIN_LIBVIRT_NET}"
    if [[ "$network_active" != yes ]]; then
        virsh net-start "$ADMIN_LIBVIRT_NET" >/dev/null \
            || die "Could not start the isolated administration network ${ADMIN_LIBVIRT_NET}"
    fi
    bridge="$(virsh net-info "$ADMIN_LIBVIRT_NET" | awk '/^Bridge:/{print $2}')" \
        || die "Could not resolve the administration bridge"
    [[ "$bridge" == "$ADMIN_BRIDGE" ]] \
        || die "Administration network ${ADMIN_LIBVIRT_NET} uses bridge ${bridge}; expected ${ADMIN_BRIDGE}"
    admin_xml="$(virsh net-dumpxml "$ADMIN_LIBVIRT_NET")" \
        || die "Could not read the administration network ${ADMIN_LIBVIRT_NET}"
    [[ "$admin_xml" == *"<ip family='ipv4' address='${ADMIN_GATEWAY}' prefix='${ADMIN_SUBNET#*/}'"* ]] \
        || die "Administration network ${ADMIN_LIBVIRT_NET} does not have ${ADMIN_GATEWAY}/${ADMIN_SUBNET#*/}"
    [[ "$admin_xml" != *"<dhcp"* ]] \
        || die "Administration network ${ADMIN_LIBVIRT_NET} must not run DHCP"
    [[ "$admin_xml" != *"<forward mode='nat'"* && "$admin_xml" != *"<forward mode='route'"* ]] \
        || die "Administration network ${ADMIN_LIBVIRT_NET} must be isolated"
}

resolve_mgmt_network() {
    local network_xml network_info
    ensure_admin_network_defined
    # The original SNO libvirt network remains the hub's primary cluster
    # network. It must keep its connected address but never supply a default.
    HUB_PRIMARY_BRIDGE="$(virsh net-info "$MGMT_LIBVIRT_NET" | awk '/^Bridge:/{print $2}')" \
        || die "Could not find the libvirt bridge for $MGMT_LIBVIRT_NET"
    network_xml="$(virsh net-dumpxml "$MGMT_LIBVIRT_NET")" \
        || die "Could not read the libvirt network for $MGMT_LIBVIRT_NET"
    network_info="$(python3 -c '
import ipaddress, sys, xml.etree.ElementTree as ET
root = ET.fromstring(sys.stdin.read())
node = root.find("ip")
if node is None:
    raise SystemExit("libvirt network has no IPv4 address")
gateway = ipaddress.IPv4Address(node.attrib["address"])
network_prefix = node.attrib.get("prefix", node.attrib.get("netmask", "24"))
network = ipaddress.IPv4Network(str(gateway) + "/" + network_prefix, strict=False)
if network.prefixlen != 24:
    raise SystemExit("the SNO primary network requires an IPv4 /24")
prefix = ".".join(str(gateway).split(".")[:3])
dhcp = node.find("dhcp")
ranges = [] if dhcp is None else [item.attrib["start"] + "-" + item.attrib["end"] for item in dhcp.findall("range")]
print(gateway, network, prefix, ",".join(ranges))
' <<<"$network_xml")" || die "Could not parse the SNO libvirt primary network"
    read -r HUB_PRIMARY_GW HUB_PRIMARY_CIDR HUB_PRIMARY_PREFIX HUB_PRIMARY_DHCP_RANGES <<<"$network_info"
    [[ -n "$HUB_PRIMARY_BRIDGE" && -n "$HUB_PRIMARY_PREFIX" ]] \
        || die "The SNO libvirt primary bridge configuration is incomplete"
    # MGMT_* names the dedicated SSH-only administration network used by the
    # Containerlab provider inventory and switches. The hub's primary network
    # is tracked separately through HUB_PRIMARY_*.
    MGMT_BRIDGE="$ADMIN_BRIDGE"
    MGMT_PREFIX="$ADMIN_PREFIX"
    MGMT_CIDR="$ADMIN_SUBNET"
    MGMT_GW="$ADMIN_GATEWAY"
    MGMT_DHCP_RANGES=""
}

resolve_fabric_network() {
    local overlap address
    [[ -n "$MGMT_BRIDGE" && -n "$MGMT_CIDR" ]] \
        || die "resolve_mgmt_network must run before resolve_fabric_network"
    [[ "$FABRIC_BRIDGE" != "$MGMT_BRIDGE" ]] \
        || die "The fabric bridge must be independent of the administration bridge ${MGMT_BRIDGE}"
    [[ "$FABRIC_BRIDGE" != "$HUB_PRIMARY_BRIDGE" ]] \
        || die "The fabric bridge must be independent of the hub primary bridge ${HUB_PRIMARY_BRIDGE}"
    [[ "$FABRIC_BRIDGE" =~ ^[A-Za-z0-9_.-]{1,15}$ ]] \
        || die "FABRIC_BRIDGE must be a Linux bridge name of at most 15 characters"
    overlap="$(python3 - "$FABRIC_SUBNET" "$MGMT_CIDR" "$HUB_PRIMARY_CIDR" <<'PY'
import ipaddress
import sys
fabric = ipaddress.ip_network(sys.argv[1], strict=True)
if fabric.prefixlen != 24:
    raise SystemExit(1)
for value in sys.argv[2:]:
    other = ipaddress.ip_network(value, strict=False)
    if fabric.overlaps(other):
        raise SystemExit(1)
PY
)" || die "FABRIC_SUBNET ${FABRIC_SUBNET} must be a /24 outside the administration subnet ${MGMT_CIDR} and hub primary subnet ${HUB_PRIMARY_CIDR}"
    for address in "$FABRIC_NETNODE_ADDRESS" "$FABRIC_HUB_ADDRESS" "$FABRIC_DNS_SERVER"; do
        python3 - "$FABRIC_SUBNET" "$address" <<'PY' \
            || die "Fabric address ${address} is not a usable host address in ${FABRIC_SUBNET}"
import ipaddress
import sys
network = ipaddress.ip_network(sys.argv[1], strict=True)
address = ipaddress.ip_address(sys.argv[2])
if address not in network or address in (network.network_address, network.broadcast_address):
    raise SystemExit(1)
PY
    done
    if ip link show "$FABRIC_BRIDGE" >/dev/null 2>&1; then
        local alias_addresses
        alias_addresses="$(ip -o -4 addr show dev "$FABRIC_BRIDGE" 2>/dev/null || true)"
        if [[ -n "$alias_addresses" ]]; then
            # The host lab operator needs one fabric address to reach the hub
            # API while all hub/tenant traffic uses the fabric path.
            [[ "$alias_addresses" == *" inet ${HUB_HOST_ADDRESS}/24 "* ]] \
                || die "Host fabric bridge ${FABRIC_BRIDGE} has an unexpected IPv4 address: ${alias_addresses}"
        fi
        local owner
        owner="$(cat "/sys/class/net/${FABRIC_BRIDGE}/ifalias" 2>/dev/null || true)"
        [[ -z "$owner" || "$owner" == "$FABRIC_BRIDGE_OWNER_ALIAS" ]] \
            || die "Host bridge ${FABRIC_BRIDGE} belongs to another owner (${owner})"
    fi
    if ip link show "$FABRIC_HUB_HOST_LINK" >/dev/null 2>&1; then
        local master
        master="$(ip -o link show "$FABRIC_HUB_HOST_LINK" | sed -n 's/.* master \([^ ]*\).*/\1/p')"
        [[ -z "$master" || "$master" == "$FABRIC_BRIDGE" ]] \
            || die "Host link ${FABRIC_HUB_HOST_LINK} already belongs to bridge ${master}"
    fi
    virsh dominfo "$MGMT_VM_NAME" >/dev/null 2>&1 \
        || die "The SNO VM ${MGMT_VM_NAME} is missing"
}

ensure_admin_hub_attachment() {
    local attached_bridge admin_dev
    attached_bridge="$(virsh domiflist "$MGMT_VM_NAME" \
        | awk -v mac="$ADMIN_HUB_MAC" '$5 == mac && !found { print $3; found = 1 }')"
    if [[ -n "$attached_bridge" && "$attached_bridge" != "$ADMIN_BRIDGE" ]]; then
        die "Hub admin interface ${ADMIN_HUB_MAC} is already attached to ${attached_bridge}; expected ${ADMIN_BRIDGE}"
    fi
    if [[ -z "$attached_bridge" ]]; then
        local secondary_mac
        secondary_mac="$(virsh domiflist "$MGMT_VM_NAME" \
            | awk -v net="$SECONDARY_LIBVIRT_NET" '$2 == "network" && $3 == net && !found { print $5; found = 1 }')"
        if [[ -n "$secondary_mac" ]]; then
            info "Detaching the unused secondary NAT NIC ${secondary_mac} from the hub before attaching administration..."
            virsh detach-interface "$MGMT_VM_NAME" network --mac "$secondary_mac" \
                --config --live >/dev/null \
                || die "Could not detach the unused secondary NIC ${secondary_mac} from ${MGMT_VM_NAME}"
            local detach_attempt
            for detach_attempt in 1 2 3 4 5 6 7 8 9 10; do
                virsh domiflist "$MGMT_VM_NAME" 2>/dev/null \
                    | awk -v mac="$secondary_mac" '$5 == mac { found = 1 } END { exit !found }' \
                    || break
                sleep 1
            done
            if virsh domiflist "$MGMT_VM_NAME" 2>/dev/null \
                | awk -v mac="$secondary_mac" '$5 == mac { found = 1 } END { exit !found }'; then
                die "The unused secondary NIC ${secondary_mac} did not detach from ${MGMT_VM_NAME}"
            fi
        fi
        if virsh domiflist "$MGMT_VM_NAME" \
            | awk -v bridge="$ADMIN_BRIDGE" '$3 == bridge { found = 1 } END { exit !found }'; then
            die "Hub already has an unowned interface on ${ADMIN_BRIDGE}"
        fi
        info "Attaching the dedicated administration NIC ${ADMIN_HUB_MAC} to the hub on ${ADMIN_BRIDGE}..."
        virsh attach-interface --domain "$MGMT_VM_NAME" --type bridge \
            --source "$ADMIN_BRIDGE" --model virtio --mac "$ADMIN_HUB_MAC" \
            --config --live >/dev/null \
            || die "Could not attach the administration NIC to ${MGMT_VM_NAME}"
    fi
    ADMIN_HUB_INTERFACE="$(hub_node_exec sh -c '
set -eu
mac="$1"
address="$2"
dev=""
for attempt in 1 2 3 4 5 6 7 8 9 10; do
  dev="$(ip -o link show | awk -v mac="$mac" "tolower(\$0) ~ (\"link/ether \" tolower(mac) \" \") {sub(/:$/, \"\", \$2); print \$2; exit}")"
  [ -n "$dev" ] && break
  sleep 1
done
[ -n "$dev" ] || { echo "hub admin NIC ${mac} was not found inside the hub" >&2; exit 1; }
con="osac-admin-${dev}"
if ! nmcli -t -f NAME connection show | grep -Fxq "$con"; then
  nmcli connection add type ethernet ifname "$dev" con-name "$con" \
    ipv4.method manual ipv4.addresses "${address}/24" \
    ipv4.never-default yes ipv6.method disabled >/dev/null
else
  nmcli connection modify "$con" connection.interface-name "$dev" \
    ipv4.method manual ipv4.addresses "${address}/24" \
    ipv4.never-default yes ipv6.method disabled >/dev/null
fi
nmcli connection up "$con" >/dev/null
ip -o -4 addr show dev "$dev" | grep -Fqw "${address}/24"
if ip route show default dev "$dev" | grep -q .; then
  echo "hub default route unexpectedly uses admin interface ${dev}" >&2
  exit 1
fi
printf "%s\n" "$dev"
' sh "$ADMIN_HUB_MAC" "$ADMIN_HUB_ADDRESS")" \
        || die "Could not configure the hub administration network interface"
    [[ "$ADMIN_HUB_INTERFACE" =~ ^[A-Za-z0-9_.-]{1,15}$ ]] \
        || die "Could not determine the hub administration interface name: ${ADMIN_HUB_INTERFACE:-empty}"
    info "Hub administration path ready on ${ADMIN_HUB_INTERFACE} (${ADMIN_HUB_ADDRESS}/24, no default route)."
}

ensure_admin_host_isolation() {
    local net addr
    # Remove legacy/Docker/libvirt NAT for the administration and hub-primary
    # segments. Neither segment may forward or masquerade traffic.
    sudo iptables -t nat -D POSTROUTING -s "$MGMT_CIDR" ! -o "$MGMT_BRIDGE" -j MASQUERADE >/dev/null 2>&1 || true
    sudo iptables -t nat -D POSTROUTING -s "$HUB_PRIMARY_CIDR" ! -o "$HUB_PRIMARY_BRIDGE" -j MASQUERADE >/dev/null 2>&1 || true
    # The upstream router needs only its fabric-facing links; keep it off the
    # administration network entirely.
    if docker inspect "$CONTAINERLAB_UPSTREAM_ROUTER" >/dev/null 2>&1; then
        for net in agentless-lab-mgmt "$ADMIN_NETWORK"; do
            if docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{println $k}}{{end}}' \
                "$CONTAINERLAB_UPSTREAM_ROUTER" 2>/dev/null | grep -Fxq "$net"; then
                info "Detaching upstream router from administration network ${net}..."
                docker network disconnect -f "$net" "$CONTAINERLAB_UPSTREAM_ROUTER" >/dev/null \
                    || die "Could not detach upstream router from ${net}"
            fi
        done
    fi
    # Allow only SSH/established traffic between OSAC (hub admin address) and
    # the switches/net-node on the administration bridge, and between the lab
    # host admin address and those endpoints for lab bootstrap/cleanup.
    sudo iptables -N OSAC-ADMIN-FWD >/dev/null 2>&1 || true
    sudo iptables -F OSAC-ADMIN-FWD
    sudo iptables -A OSAC-ADMIN-FWD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    for addr in "$ADMIN_SWITCH_ONE_ADDRESS" "$ADMIN_SWITCH_TWO_ADDRESS"; do
        sudo iptables -A OSAC-ADMIN-FWD -s "$ADMIN_HUB_ADDRESS/32" -d "$addr/32" -p tcp --dport 22 -j ACCEPT
        sudo iptables -A OSAC-ADMIN-FWD -s "$ADMIN_GATEWAY/32" -d "$addr/32" -p tcp --dport 22 -j ACCEPT
    done
    sudo iptables -A OSAC-ADMIN-FWD -s "$ADMIN_HUB_ADDRESS/32" -d "$ADMIN_NETNODE_ADDRESS/32" -p tcp --dport "$ADMIN_NETNODE_SSH_PORT" -j ACCEPT
    sudo iptables -A OSAC-ADMIN-FWD -s "$ADMIN_GATEWAY/32" -d "$ADMIN_NETNODE_ADDRESS/32" -p tcp --dport "$ADMIN_NETNODE_SSH_PORT" -j ACCEPT
    for addr in "$ADMIN_SWITCH_ONE_ADDRESS" "$ADMIN_SWITCH_TWO_ADDRESS"; do
        sudo iptables -A OSAC-ADMIN-FWD -s "$ADMIN_NETNODE_ADDRESS/32" -d "$addr/32" -p tcp --dport 22 -j ACCEPT
    done
    sudo iptables -A OSAC-ADMIN-FWD -j DROP
    sudo iptables -C FORWARD -i "$MGMT_BRIDGE" -o "$MGMT_BRIDGE" -j OSAC-ADMIN-FWD >/dev/null 2>&1 \
        || sudo iptables -I FORWARD 1 -i "$MGMT_BRIDGE" -o "$MGMT_BRIDGE" -j OSAC-ADMIN-FWD
    sudo iptables -N OSAC-ADMIN-IN >/dev/null 2>&1 || true
    sudo iptables -F OSAC-ADMIN-IN
    sudo iptables -A OSAC-ADMIN-IN -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    sudo iptables -A OSAC-ADMIN-IN -j DROP
    sudo iptables -C INPUT -i "$MGMT_BRIDGE" -j OSAC-ADMIN-IN >/dev/null 2>&1 \
        || sudo iptables -I INPUT 1 -i "$MGMT_BRIDGE" -j OSAC-ADMIN-IN
    sudo iptables -N OSAC-ADMIN-OUT >/dev/null 2>&1 || true
    sudo iptables -F OSAC-ADMIN-OUT
    sudo iptables -A OSAC-ADMIN-OUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
    for addr in "$ADMIN_SWITCH_ONE_ADDRESS" "$ADMIN_SWITCH_TWO_ADDRESS"; do
        sudo iptables -A OSAC-ADMIN-OUT -d "$addr/32" -p tcp --dport 22 -j ACCEPT
    done
    sudo iptables -A OSAC-ADMIN-OUT -d "$ADMIN_NETNODE_ADDRESS/32" -p tcp --dport "$ADMIN_NETNODE_SSH_PORT" -j ACCEPT
    sudo iptables -A OSAC-ADMIN-OUT -j DROP
    sudo iptables -C OUTPUT -o "$MGMT_BRIDGE" -j OSAC-ADMIN-OUT >/dev/null 2>&1 \
        || sudo iptables -I OUTPUT 1 -o "$MGMT_BRIDGE" -j OSAC-ADMIN-OUT
    # No forwarding on the legacy hub-primary bridge either; its local
    # hub<->host control connection is handled by INPUT/OUTPUT.
    for direction in "-i $HUB_PRIMARY_BRIDGE" "-o $HUB_PRIMARY_BRIDGE"; do
        # shellcheck disable=SC2086
        sudo iptables -C FORWARD ${direction} -j DROP >/dev/null 2>&1 \
            || sudo iptables -I FORWARD 1 ${direction} -j DROP
    done
}

hub_node_exec() {
    [[ -n "$MGMT_NODE_NAME" ]] \
        || MGMT_NODE_NAME="$(oc get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)" \
        || die "Could not resolve the hub node name"
    [[ -n "$MGMT_NODE_NAME" ]] || die "The hub node name is empty"
    oc debug "node/${MGMT_NODE_NAME}" -- chroot /host "$@" 2>/dev/null
}

ensure_host_fabric_bridge() {
    local owner master alias_addresses direction
    if ! ip link show "$FABRIC_BRIDGE" >/dev/null 2>&1; then
        info "Creating the isolated fabric bridge ${FABRIC_BRIDGE}..."
        sudo ip link add "$FABRIC_BRIDGE" type bridge \
            || die "Could not create the host fabric bridge ${FABRIC_BRIDGE}"
        sudo ip link set dev "$FABRIC_BRIDGE" alias "$FABRIC_BRIDGE_OWNER_ALIAS" \
            || die "Could not mark ownership of the host fabric bridge ${FABRIC_BRIDGE}"
    fi
    owner="$(cat "/sys/class/net/${FABRIC_BRIDGE}/ifalias" 2>/dev/null || true)"
    if [[ -z "$owner" ]]; then
        sudo ip link set dev "$FABRIC_BRIDGE" alias "$FABRIC_BRIDGE_OWNER_ALIAS" \
            || die "Could not mark ownership of the host fabric bridge ${FABRIC_BRIDGE}"
    elif [[ "$owner" != "$FABRIC_BRIDGE_OWNER_ALIAS" ]]; then
        die "Refusing to use host fabric bridge ${FABRIC_BRIDGE} with unexpected owner ${owner}"
    fi
    alias_addresses="$(ip -o -4 addr show dev "$FABRIC_BRIDGE" 2>/dev/null || true)"
    if [[ -n "$alias_addresses" && "$alias_addresses" != *" inet ${HUB_HOST_ADDRESS}/24 "* ]]; then
        die "Host fabric bridge ${FABRIC_BRIDGE} has an unexpected IPv4 address: ${alias_addresses}"
    fi
    sudo ip addr replace "${HUB_HOST_ADDRESS}/24" dev "$FABRIC_BRIDGE" \
        || die "Could not assign the host fabric operator address ${HUB_HOST_ADDRESS}/24"
    sudo ip link set dev "$FABRIC_BRIDGE" mtu 1500
    sudo ip link set dev "$FABRIC_BRIDGE" up
    ip link show "$FABRIC_HUB_HOST_LINK" >/dev/null 2>&1 \
        || die "Fabric switch host link ${FABRIC_HUB_HOST_LINK} is missing; deploy the Containerlab topology first"
    master="$(ip -o link show "$FABRIC_HUB_HOST_LINK" | sed -n 's/.* master \([^ ]*\).*/\1/p')"
    if [[ -z "$master" ]]; then
        sudo ip link set "$FABRIC_HUB_HOST_LINK" master "$FABRIC_BRIDGE" \
            || die "Could not connect ${FABRIC_HUB_HOST_LINK} to ${FABRIC_BRIDGE}"
    elif [[ "$master" != "$FABRIC_BRIDGE" ]]; then
        die "Host link ${FABRIC_HUB_HOST_LINK} belongs to another bridge ${master}"
    fi
    sudo ip link set dev "$FABRIC_HUB_HOST_LINK" mtu 1500
    sudo ip link set dev "$FABRIC_HUB_HOST_LINK" up
    sysctl -w "net.ipv4.conf.${FABRIC_BRIDGE}.rp_filter=0" >/dev/null 2>&1 || true
    sysctl -w "net.ipv4.conf.${LAB_EDGE_BRIDGE}.rp_filter=0" >/dev/null 2>&1 || true
    if [[ "$(sysctl -n net.bridge.bridge-nf-call-iptables 2>/dev/null || printf 0)" == 1 ]]; then
        for direction in --physdev-in --physdev-out; do
            sudo iptables -C FORWARD -m physdev --physdev-is-bridged \
                "$direction" "$FABRIC_HUB_HOST_LINK" -j ACCEPT >/dev/null 2>&1 \
                || sudo iptables -I FORWARD 1 -m physdev --physdev-is-bridged \
                    "$direction" "$FABRIC_HUB_HOST_LINK" -j ACCEPT \
                || die "Could not allow bridged fabric frames on ${FABRIC_HUB_HOST_LINK}"
        done
    fi
}

ensure_hub_fabric_attachment() {
    local attached_bridge routes route_spec target
    local -a route_specs=()
    attached_bridge="$(virsh domiflist "$MGMT_VM_NAME" \
        | awk -v mac="$FABRIC_HUB_MAC" '$5 == mac && !found { print $3; found = 1 }')"
    if [[ -n "$attached_bridge" && "$attached_bridge" != "$FABRIC_BRIDGE" ]]; then
        die "Hub fabric interface ${FABRIC_HUB_MAC} is already attached to ${attached_bridge}; expected ${FABRIC_BRIDGE}"
    fi
    if [[ -z "$attached_bridge" ]]; then
        if virsh domiflist "$MGMT_VM_NAME" \
            | awk -v bridge="$FABRIC_BRIDGE" '$3 == bridge { found = 1 } END { exit !found }'; then
            die "Hub already has an unowned interface on ${FABRIC_BRIDGE}"
        fi
        info "Attaching a fabric-facing NIC on ${FABRIC_BRIDGE} to the hub..."
        virsh attach-interface --domain "$MGMT_VM_NAME" --type bridge \
            --source "$FABRIC_BRIDGE" --model virtio --mac "$FABRIC_HUB_MAC" \
            --config --live >/dev/null \
            || die "Could not attach the fabric-facing NIC to ${MGMT_VM_NAME}"
    fi
    for target in "${FABRIC_EXTERNAL_SUBNETS[@]}"; do
        route_specs+=("${target} ${FABRIC_NETNODE_ADDRESS}")
    done
    routes="$(IFS=,; printf '%s' "${route_specs[*]}")"
    FABRIC_HUB_INTERFACE="$(hub_node_exec sh -c '
set -eu
mac="$1"
address="$2"
routes="$3"
dev=""
for attempt in 1 2 3 4 5; do
  dev="$(ip -o link show | awk -v mac="$mac" "tolower(\$0) ~ (\"link/ether \" tolower(mac) \" \") {sub(/:$/, \"\", \$2); print \$2; exit}")"
  [ -n "$dev" ] && break
  sleep 1
done
[ -n "$dev" ] || { echo "hub fabric NIC ${mac} was not found inside the hub" >&2; exit 1; }
con="osac-fabric-${dev}"
if ! nmcli -t -f NAME connection show | grep -Fxq "$con"; then
  active="$(nmcli -t -f DEVICE,NAME connection show --active | awk -F: -v d="$dev" "\$1 == d { print \$2; exit }")"
  if [ -n "$active" ]; then
    method="$(nmcli -g ipv4.method connection show "$active" 2>/dev/null || true)"
    if [ "$method" = manual ]; then
      echo "hub fabric device ${dev} already uses foreign manual connection ${active}" >&2
      exit 1
    fi
  fi
  nmcli connection add type ethernet ifname "$dev" con-name "$con" \
    ipv4.method manual ipv4.addresses "${address}/24" \
    ipv4.never-default yes ipv6.method disabled \
    ipv4.routes "$routes" >/dev/null
else
  nmcli connection modify "$con" connection.interface-name "$dev" \
    ipv4.method manual ipv4.addresses "${address}/24" \
    ipv4.gateway "" ipv4.never-default yes ipv6.method disabled \
    ipv4.routes "$routes" >/dev/null
fi
nmcli connection up "$con" >/dev/null
ip -o -4 addr show dev "$dev" | grep -Fqw "${address}/24"
if ip route show default dev "$dev" | grep -q .; then
  echo "hub fabric interface ${dev} unexpectedly carries a default route" >&2
  exit 1
fi
for target in 10.200.0.2 198.18.0.3 192.0.2.2; do
  ip route get "$target" | grep -q "dev ${dev}" || {
    echo "hub route to ${target} does not use fabric interface ${dev}" >&2
    exit 1
  }
done
printf "%s\n" "$dev"
' sh "$FABRIC_HUB_MAC" "$FABRIC_HUB_ADDRESS" "$routes")" \
        || die "Could not configure the hub fabric-facing network path"
    [[ "$FABRIC_HUB_INTERFACE" =~ ^[A-Za-z0-9_.-]{1,15}$ ]] \
        || die "Could not determine the hub fabric interface name: ${FABRIC_HUB_INTERFACE:-empty}"
    info "Hub MetalLB fabric interface ready on ${FABRIC_HUB_INTERFACE} (${FABRIC_HUB_ADDRESS}/24, no default route)."
}

ensure_lab_metallb_fabric_endpoint() {
    [[ -n "$FABRIC_HUB_INTERFACE" ]] \
        || die "The hub fabric interface is not resolved before configuring MetalLB"
    python3 - "$FABRIC_SUBNET" "$FABRIC_METALLB_RANGE" <<'PY' \
        || die "FABRIC_METALLB_RANGE ${FABRIC_METALLB_RANGE} is not inside ${FABRIC_SUBNET}"
import ipaddress
import sys
network = ipaddress.ip_network(sys.argv[1], strict=True)
start, end = sys.argv[2].split("-", 1)
first, last = ipaddress.ip_address(start), ipaddress.ip_address(end)
if first not in network or last not in network or first > last:
    raise SystemExit(1)
PY
    if ! oc get crd ipaddresspools.metallb.io >/dev/null 2>&1 \
        || ! oc -n metallb-system get ipaddresspool caas-address-pool >/dev/null 2>&1; then
        if [[ "$VLAN_E2E_CAAS_LAB" == true ]]; then
            die "The CaaS lab requires the MetalLB caas-address-pool"
        fi
        info "MetalLB caas-address-pool is absent in this profile; skipping fabric VIP configuration."
        return 0
    fi
    oc -n metallb-system patch ipaddresspool caas-address-pool --type=merge \
        -p "{\"spec\":{\"addresses\":[\"${FABRIC_METALLB_RANGE}\"]}}" >/dev/null \
        || die "Could not place the MetalLB address pool on fabric ${FABRIC_SUBNET}"
    oc -n metallb-system patch l2advertisement caas-l2-advertisement --type=merge \
        -p "{\"spec\":{\"interfaces\":[\"${FABRIC_HUB_INTERFACE}\"],\"ipAddressPools\":[\"caas-address-pool\"]}}" >/dev/null \
        || die "Could not bind the MetalLB L2 advertisement to fabric interface ${FABRIC_HUB_INTERFACE}"
    oc -n metallb-system get ipaddresspool caas-address-pool -o json \
        | jq -e --arg range "$FABRIC_METALLB_RANGE" '.spec.addresses == [$range]' >/dev/null \
        || die "MetalLB caas-address-pool did not retain the fabric range ${FABRIC_METALLB_RANGE}"
    oc -n metallb-system get l2advertisement caas-l2-advertisement -o json \
        | jq -e --arg iface "$FABRIC_HUB_INTERFACE" \
            '.spec.interfaces == [$iface] and .spec.ipAddressPools == ["caas-address-pool"]' >/dev/null \
        || die "MetalLB L2 advertisement did not retain fabric interface ${FABRIC_HUB_INTERFACE}"
    info "MetalLB address pool ${FABRIC_METALLB_RANGE} is advertised on ${FABRIC_HUB_INTERFACE}."
}

ensure_netnode_fabric_default_vlan() {
    docker exec "$CONTAINERLAB_NET_NODE" sh -c '
set -eu
eth="$1"
address="$2"
gateway="$3"
mgmt_gateway="$4"
peer_address="$5"
client_address="$6"
ip link set "$eth" mtu 1500
if ! ip -o -4 addr show dev "$eth" | grep -Fqw "${address}/24"; then
  ip addr add "${address}/24" dev "$eth"
fi
while read -r line; do
  case "$line" in
    "default via ${mgmt_gateway} dev eth0"*)
      ip route del default via "$mgmt_gateway" dev eth0 || true;;
  esac
done < <(ip route show default)
if ! ip -o -4 addr show dev eth2 | grep -Fqw "${peer_address}/30"; then
  ip addr add "${peer_address}/30" dev eth2
fi
ip route replace default via "$client_address" dev eth2
' sh eth1 "$FABRIC_NETNODE_ADDRESS" "$FABRIC_HUB_ADDRESS" "$MGMT_GW" \
        192.0.2.1 192.0.2.2 \
        || die "Could not configure the net-node fabric default VLAN path"
}

ensure_netnode_isolation() {
    docker exec "$CONTAINERLAB_NET_NODE" sh -c '
set -eu
admin_cidr="$1"
hub_primary_cidr="$2"
ssh_port="$3"
for iface in eth1 eth2 "osacvn+"; do
  iptables -C INPUT -i "$iface" -d "$admin_cidr" -j DROP >/dev/null 2>&1 || \
    iptables -I INPUT 1 -i "$iface" -d "$admin_cidr" -j DROP
done
for iface in eth2 "osacvn+"; do
  iptables -C INPUT -i "$iface" -d "$hub_primary_cidr" -j DROP >/dev/null 2>&1 || \
    iptables -I INPUT 1 -i "$iface" -d "$hub_primary_cidr" -j DROP
done
while iptables -C INPUT -d "$hub_primary_cidr" -i eth1 -j DROP >/dev/null 2>&1; do
  iptables -D INPUT -d "$hub_primary_cidr" -i eth1 -j DROP
done
iptables -C FORWARD -i eth0 ! -o eth0 -j DROP >/dev/null 2>&1 || \
  iptables -I FORWARD 1 -i eth0 ! -o eth0 -j DROP
iptables -C FORWARD ! -i eth0 -o eth0 -j DROP >/dev/null 2>&1 || \
  iptables -I FORWARD 1 ! -i eth0 -o eth0 -j DROP
iptables -N OSAC-ADMIN-IN >/dev/null 2>&1 || true
iptables -F OSAC-ADMIN-IN
iptables -A OSAC-ADMIN-IN -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A OSAC-ADMIN-IN -p tcp --dport "$ssh_port" -j ACCEPT
iptables -A OSAC-ADMIN-IN -j DROP
iptables -C INPUT -i eth0 -j OSAC-ADMIN-IN >/dev/null 2>&1 || \
  iptables -I INPUT 1 -i eth0 -j OSAC-ADMIN-IN
' sh "$MGMT_CIDR" "$HUB_PRIMARY_CIDR" "$ADMIN_NETNODE_SSH_PORT" \
        || die "Could not install the net-node management/fabric isolation rules"
}

ensure_upstream_router_edge_and_isolation() {
    local net_info router_pid edge_if edge_interface ipv4 route route_spec cidr
    if ! docker network inspect "$LAB_EDGE_NETWORK" >/dev/null 2>&1; then
        info "Creating the isolated lab-edge network ${LAB_EDGE_NETWORK}..."
        docker network create --driver bridge --subnet "$LAB_EDGE_SUBNET" \
            --gateway "$LAB_EDGE_GATEWAY" \
            --opt "com.docker.network.bridge.name=${LAB_EDGE_BRIDGE}" \
            "$LAB_EDGE_NETWORK" >/dev/null \
            || die "Could not create the isolated lab-edge network ${LAB_EDGE_NETWORK}"
    fi
    net_info="$(docker network inspect "$LAB_EDGE_NETWORK" \
        | jq -r '.[0] | [.IPAM.Config[0].Subnet, .IPAM.Config[0].Gateway, .Options["com.docker.network.bridge.name"]] | @tsv')"
    [[ "$net_info" == "${LAB_EDGE_SUBNET}"$'\t'"${LAB_EDGE_GATEWAY}"$'\t'"${LAB_EDGE_BRIDGE}" ]] \
        || die "Docker network ${LAB_EDGE_NETWORK} does not match the expected lab-edge configuration: ${net_info}"
    ipv4="$(docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" ip -o -4 addr show 2>/dev/null \
        | awk -v ip="$LAB_EDGE_ROUTER_ADDRESS" '$4 ~ ("^" ip "/") && !found { print $2; found = 1 }')"
    if [[ -z "$ipv4" ]]; then
        docker network connect --driver-opt "com.docker.network.endpoint.ifname=${LAB_EDGE_ROUTER_INTERFACE}" \
            --ip "$LAB_EDGE_ROUTER_ADDRESS" "$LAB_EDGE_NETWORK" \
            "$CONTAINERLAB_UPSTREAM_ROUTER" >/dev/null \
            || die "Could not attach the upstream router to ${LAB_EDGE_NETWORK}"
        ipv4="$LAB_EDGE_ROUTER_INTERFACE"
    fi
    edge_if="$ipv4"
    docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" sh -c '
set -eu
edge_if="$1"
gateway="$2"
peer_address="$3"
node_address="$4"
pool_cidr="$5"
fabric_subnet="$6"
ip link set "$edge_if" mtu 1500 2>/dev/null || true
ip addr add "${peer_address}/30" dev eth1 2>/dev/null || true
ip route replace default via "$gateway" dev "$edge_if"
ip route replace "$pool_cidr" via "$node_address" dev eth1
ip route replace "$fabric_subnet" via "$node_address" dev eth1
' sh "$edge_if" "$LAB_EDGE_GATEWAY" 192.0.2.2 192.0.2.1 198.18.0.0/24 "$FABRIC_SUBNET" \
        || die "Could not configure the upstream-router fabric/edge routing"
    route="$(ip route show 192.0.2.0/30 2>/dev/null || true)"
    if [[ -n "$route" && "$route" != *"via ${LAB_EDGE_ROUTER_ADDRESS} dev ${LAB_EDGE_BRIDGE}"* ]]; then
        die "Refusing to replace unexpected host route for 192.0.2.0/30: ${route}"
    fi
    if [[ -z "$route" ]]; then
        sudo ip route add 192.0.2.0/30 via "$LAB_EDGE_ROUTER_ADDRESS" dev "$LAB_EDGE_BRIDGE" \
            || die "Could not route the fabric probe link via the lab-edge router"
    fi
    route="$(ip route show 198.18.0.0/24 2>/dev/null || true)"
    if [[ -n "$route" && "$route" != *"via ${LAB_EDGE_ROUTER_ADDRESS} dev ${LAB_EDGE_BRIDGE}"* ]]; then
        die "Refusing to replace unexpected host route for 198.18.0.0/24: ${route}"
    fi
    if [[ -z "$route" ]]; then
        sudo ip route add 198.18.0.0/24 via "$LAB_EDGE_ROUTER_ADDRESS" dev "$LAB_EDGE_BRIDGE" \
            || die "Could not route the ExternalIP pool via the lab-edge router"
    fi
    route="$(ip route show "$FABRIC_SUBNET" 2>/dev/null || true)"
    if [[ -n "$route" && "$route" != *"via ${LAB_EDGE_ROUTER_ADDRESS} dev ${LAB_EDGE_BRIDGE}"* ]]; then
        die "Refusing to replace unexpected host route for ${FABRIC_SUBNET}: ${route}"
    fi
    if [[ -z "$route" ]]; then
        sudo ip route add "$FABRIC_SUBNET" via "$LAB_EDGE_ROUTER_ADDRESS" dev "$LAB_EDGE_BRIDGE" \
            || die "Could not route the fabric subnet via the lab-edge router"
    fi
    sudo iptables -t mangle -C PREROUTING -i "$LAB_EDGE_BRIDGE" -j MARK --set-xmark "${LAB_EDGE_NAT_MARK}/0xffffffff" >/dev/null 2>&1 \
        || sudo iptables -t mangle -A PREROUTING -i "$LAB_EDGE_BRIDGE" -j MARK --set-xmark "${LAB_EDGE_NAT_MARK}/0xffffffff" \
        || die "Could not mark outer lab-edge traffic for masquerading"
    for route_spec in 192.0.2.0/30 198.18.0.0/24 "$FABRIC_SUBNET"; do
        # Replace any older broad rule that also masqueraded fabric-bridged
        # traffic on the host bridge. Only traffic arriving from the lab-edge
        # router needs outer-edge translation before leaving the host.
        sudo iptables -t nat -D POSTROUTING -s "$route_spec" ! -o "$LAB_EDGE_BRIDGE" -j MASQUERADE >/dev/null 2>&1 || true
        sudo iptables -t nat -C POSTROUTING -s "$route_spec" -m mark --mark "$LAB_EDGE_NAT_MARK" ! -o "$LAB_EDGE_BRIDGE" -j MASQUERADE >/dev/null 2>&1 \
            || sudo iptables -t nat -A POSTROUTING -s "$route_spec" -m mark --mark "$LAB_EDGE_NAT_MARK" ! -o "$LAB_EDGE_BRIDGE" -j MASQUERADE \
            || die "Could not install the outer lab-edge NAT for ${route_spec}"
    done
    docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    router_pid="$(docker inspect -f '{{.State.Pid}}' "$CONTAINERLAB_UPSTREAM_ROUTER")" \
        || die "Could not resolve the upstream-router network namespace"
    [[ "$router_pid" =~ ^[1-9][0-9]*$ ]] \
        || die "The upstream-router namespace PID is invalid"
    for edge_interface in eth1 eth2; do
        for cidr in "$MGMT_CIDR" "$HUB_PRIMARY_CIDR"; do
            if ! sudo nsenter -t "$router_pid" -n iptables -C INPUT -i "$edge_interface" -d "$cidr" -j DROP >/dev/null 2>&1; then
                sudo nsenter -t "$router_pid" -n iptables -I INPUT 1 -i "$edge_interface" -d "$cidr" -j DROP \
                    || die "Could not isolate upstream-router management input on ${edge_interface}"
            fi
        done
    done
}

resolve_osac_domains() {
    local ingress_domain base_domain
    ingress_domain="$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}' 2>/dev/null)" || return 1
    base_domain="$(oc get dns.config/cluster -o jsonpath='{.spec.baseDomain}' 2>/dev/null || true)"
    if [[ -z "$base_domain" && "$ingress_domain" == apps.* ]]; then
        base_domain="${ingress_domain#apps.}"
    fi
    [[ "$ingress_domain" =~ ^[A-Za-z0-9.-]+$ && "$base_domain" =~ ^[A-Za-z0-9.-]+$ ]] || return 1
    printf '%s\n%s\n' "$ingress_domain" "$base_domain"
}

ensure_fabric_provisioning_dns() {
    local cluster_domain base_domain
    local -a domains=()
    mapfile -t domains < <(resolve_osac_domains) || true
    [[ "${#domains[@]}" -eq 2 ]] \
        || die "Could not resolve the hub ingress and base domains for fabric DNS"
    cluster_domain="${domains[0]}"
    base_domain="${domains[1]}"
    docker exec -i "$CONTAINERLAB_NET_NODE" sh -c '
set -eu
address="$1"
dhcp_range="$2"
pid_file="$3"
lease_file="$4"
log_file="$5"
cluster_domain="$6"
hub_address="$7"
base_domain="$8"
conf="/etc/agentless-net/fabric-default-dnsmasq.conf"
mkdir -p /etc/agentless-net
cat >"$conf" <<EOF
# OSAC AgentlessNet fabric default VLAN DNS/DHCP
port=53
listen-address=${address}
interface=eth1
bind-interfaces
no-hosts
no-resolv
server=127.0.0.11
local=/${base_domain}/
address=/.${cluster_domain}/${hub_address}
dhcp-range=${dhcp_range},255.255.255.0,12h
dhcp-option=option:router,${address}
dhcp-option=option:dns-server,${address}
dhcp-leasefile=${lease_file}
pid-file=${pid_file}
user=root
cache-size=1000
EOF
chmod 0600 "$conf"
if [ -f "$pid_file" ]; then
  old_pid="$(cat "$pid_file" 2>/dev/null || true)"
  if [ -n "$old_pid" ] && tr "\0" " " <"/proc/${old_pid}/cmdline" 2>/dev/null | grep -Fq -- "--conf-file=${conf}"; then
    kill "$old_pid" 2>/dev/null || true
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$old_pid" 2>/dev/null || break
      sleep 0.2
    done
    if kill -0 "$old_pid" 2>/dev/null; then
      kill -9 "$old_pid" 2>/dev/null || true
    fi
  fi
  rm -f "$pid_file"
fi
' sh "$FABRIC_DNS_SERVER" "$FABRIC_PROVISIONING_DHCP_RANGE" \
        "$FABRIC_DNS_PID_FILE" "$FABRIC_DNS_LEASE_FILE" "$FABRIC_DNS_LOG_FILE" \
        "$cluster_domain" "$FABRIC_HUB_ADDRESS" "$base_domain" \
        || die "Could not render the lab fabric default VLAN DNS/DHCP configuration"
    if ! docker exec "$CONTAINERLAB_NET_NODE" sh -c \
        'test -s "$1" && nslookup quay.io "$2" >/dev/null 2>&1' \
        sh "$FABRIC_DNS_PID_FILE" "$FABRIC_DNS_SERVER" >/dev/null 2>&1; then
        info "Starting the lab fabric default VLAN DNS/DHCP service on ${FABRIC_DNS_SERVER}..."
        docker exec -d "$CONTAINERLAB_NET_NODE" dnsmasq --keep-in-foreground \
            --conf-file=/etc/agentless-net/fabric-default-dnsmasq.conf \
            >/dev/null 2>&1 \
            || die "Could not start the lab fabric default VLAN DNS/DHCP service"
        local attempt
        for ((attempt = 1; attempt <= 15; attempt++)); do
            if docker exec "$CONTAINERLAB_NET_NODE" nslookup quay.io "$FABRIC_DNS_SERVER" >/dev/null 2>&1; then
                break
            fi
            sleep 1
        done
        docker exec "$CONTAINERLAB_NET_NODE" nslookup quay.io "$FABRIC_DNS_SERVER" >/dev/null 2>&1 \
            || die "The lab fabric default VLAN DNS service did not answer on ${FABRIC_DNS_SERVER}:53"
    fi
    docker exec "$CONTAINERLAB_NET_NODE" sh -c \
        'nslookup -type=A "$1" "$2" 2>/dev/null | grep -Fqw "$3"' \
        sh "assisted-service-multicluster-engine.${cluster_domain}" \
        "$FABRIC_DNS_SERVER" "$FABRIC_HUB_ADDRESS" \
        || die "The lab fabric DNS service does not resolve hub Routes to ${FABRIC_HUB_ADDRESS}"
}

ensure_hub_provisioning_heartbeat_path() {
    local status
    status="$(hub_node_exec sh -c '
set -eu
ip link show dev br-ex >/dev/null 2>&1 || {
  echo "hub OVS bridge br-ex is missing" >&2
  exit 1
}
current="$(sysctl -n net.ipv4.conf.br-ex.rp_filter 2>/dev/null || true)"
changed=false
if [ "$current" != 2 ]; then
  sysctl -w net.ipv4.conf.br-ex.rp_filter=2 >/dev/null
  changed=true
fi
value="$(sysctl -n net.ipv4.conf.br-ex.rp_filter)"
[ "$value" = 2 ] || {
  echo "hub br-ex rp_filter is ${value:-empty}, expected loose mode 2" >&2
  exit 1
}
if [ "$changed" = true ]; then printf changed; else printf unchanged; fi
')" || die "Could not configure loose reverse-path filtering on hub br-ex for provisioning heartbeats"
    if [[ "$status" == changed ]]; then
        info "Enabled loose reverse-path filtering on hub br-ex for provisioning heartbeats."
    else
        info "Reusing hub br-ex with loose reverse-path filtering for provisioning heartbeats."
    fi
}

ensure_fabric_isolation() {
    resolve_fabric_network
    ensure_admin_host_isolation
    ensure_host_fabric_bridge
    ensure_upstream_router_edge_and_isolation
    ensure_netnode_fabric_default_vlan
    ensure_netnode_isolation
    ensure_netnode_hub_gateway
    ensure_admin_hub_attachment
    ensure_hub_host_api_entry
    ensure_hub_primary_on_fabric
    ensure_hub_fabric_attachment
    ensure_hub_provisioning_heartbeat_path
    ensure_lab_metallb_fabric_endpoint
    ensure_fabric_provisioning_dns
    ensure_hub_fabric_dns
}

ensure_hub_fabric_dns() {
    local attempt
    local -a domains=()
    mapfile -t domains < <(resolve_osac_domains) || true
    [[ "${#domains[@]}" -eq 2 ]] \
        || die "Could not resolve the hub base domain for fabric DNS"
    local base_domain="${domains[1]}"
    hub_node_exec sh -c '
set -eu
dns_server="$1"
base_domain="$2"
mkdir -p /etc/dnsmasq.d
cat >/etc/dnsmasq.d/10-osac-fabric-upstream.conf <<EOF
# OSAC lab fabric DNS upstream
no-resolv
server=${dns_server}
local=/${base_domain}/
EOF
chmod 0644 /etc/dnsmasq.d/10-osac-fabric-upstream.conf
if systemctl list-unit-files dnsmasq.service >/dev/null 2>&1; then
  systemctl restart dnsmasq
fi
con="$(nmcli -t -f NAME,DEVICE connection show | awk -F: -v d="br-ex" "\$2 == d { print \$1; exit }")"
local_ip="$(ip -o -4 addr show dev br-ex | awk "{for (i = 1; i <= NF; i++) if (\$i == \"inet\") { split(\$(i + 1), a, \"/\"); print a[1]; exit }}")"
[ -n "$local_ip" ] || { echo "hub br-ex has no IPv4 address" >&2; exit 1; }
if [ -n "$con" ]; then
  nmcli connection modify "$con" ipv4.ignore-auto-dns yes ipv4.dns "$local_ip" >/dev/null
fi
search_line="$(grep -E "^search " /etc/resolv.conf | head -n 1 || true)"
{
  echo "# OSAC lab fabric DNS only"
  [ -z "$search_line" ] || printf "%s\n" "$search_line"
  printf "nameserver %s\n" "$local_ip"
} >/etc/resolv.conf
if grep -Eq "^nameserver (192\\.168\\.162\\.1|192\\.168\\.180\\.1)$" /etc/resolv.conf; then
  echo "management nameserver remains in hub resolv.conf" >&2
  exit 1
fi
getent ahostsv4 quay.io >/dev/null || getent hosts quay.io >/dev/null || {
  echo "hub DNS did not resolve through fabric upstream ${dns_server}" >&2
  exit 1
}
' sh "$FABRIC_DNS_SERVER" "$base_domain" \
        || die "Could not configure hub DNS to use the fabric upstream"
    oc delete pods -n openshift-dns \
        -l dns.operator.openshift.io/daemonset-dns=default \
        --wait=true --timeout=60s >/dev/null 2>&1 || true
    for ((attempt = 1; attempt <= 60; attempt++)); do
        if [[ "$(oc get pods -n openshift-dns \
            -l dns.operator.openshift.io/daemonset-dns=default \
            -o jsonpath='{range .items[*]}{range .status.conditions[?(@.type=="Ready")]}{.status}{end}{end}' \
            2>/dev/null || true)" == True ]]; then
            break
        fi
        sleep 2
    done
    [[ "$(oc get pods -n openshift-dns \
        -l dns.operator.openshift.io/daemonset-dns=default \
        -o jsonpath='{range .items[*]}{range .status.conditions[?(@.type=="Ready")]}{.status}{end}{end}' \
        2>/dev/null || true)" == True ]] \
        || die "CoreDNS did not become ready after refreshing the lab DNS"
}
ensure_hub_host_api_entry() {
    local api_host api_int_host base_domain
    local -a domains=()
    mapfile -t domains < <(resolve_osac_domains) || true
    [[ "${#domains[@]}" -eq 2 ]] \
        || die "Could not resolve the hub ingress and base domains for the host API entry"
    base_domain="${domains[1]}"
    api_host="api.${base_domain}"
    api_int_host="api-int.${base_domain}"
    sudo sed -i '/# OSAC-9167 lab hub$/d' /etc/hosts \
        || die "Could not refresh the lab hub API host entry"
    printf '%s %s %s # OSAC-9167 lab hub\n' \
        "$HUB_PRIMARY_ADDRESS" "$api_host" "$api_int_host" \
        | sudo tee -a /etc/hosts >/dev/null \
        || die "Could not add the lab hub API host entry"
}

ensure_hub_primary_on_fabric() {
    local primary_if primary_master primary_mac old_bridge xml_file
    old_bridge="$(virsh net-info "$MGMT_LIBVIRT_NET" 2>/dev/null | awk '/^Bridge:/{print $2}')"
    primary_mac="$(virsh domiflist "$MGMT_VM_NAME" 2>/dev/null \
        | awk -v net="$MGMT_LIBVIRT_NET" '$2 == "network" && $3 == net && !found { print tolower($5); found = 1 }')"
    if [[ -z "$primary_mac" ]]; then
        primary_mac="$(virsh net-dumpxml "$MGMT_LIBVIRT_NET" 2>/dev/null | python3 -c '
import sys, xml.etree.ElementTree as ET
root = ET.fromstring(sys.stdin.read())
name = sys.argv[1]
hosts = [item for item in root.findall(".//host") if item.attrib.get("mac")]
named = [item for item in hosts if item.attrib.get("name") == name]
selected = named[0] if named else (hosts[0] if len(hosts) == 1 else None)
if selected is not None:
    print(selected.attrib["mac"].lower())
' "$MGMT_VM_NAME")" || true
    fi
    [[ -n "$primary_mac" ]] \
        || die "Could not resolve the hub primary NIC MAC from ${MGMT_LIBVIRT_NET}"
    primary_if="$(virsh domiflist "$MGMT_VM_NAME" 2>/dev/null \
        | awk -v mac="$primary_mac" 'tolower($5) == mac && !found { print $1; found = 1 }')"
    [[ -n "$primary_if" ]] \
        || die "Could not resolve the hub primary interface for ${primary_mac}"
    xml_file="$(mktemp "${TMPDIR:-/tmp}/osac-hub-domain.XXXXXX")"
    if ! virsh dumpxml --inactive "$MGMT_VM_NAME" >"$xml_file"; then
        rm -f "$xml_file"
        die "Could not read the persistent hub domain XML"
    fi
    if ! python3 - "$xml_file" "$primary_mac" "$FABRIC_BRIDGE" <<'PY'
import sys
import xml.etree.ElementTree as ET

path, mac, bridge = sys.argv[1:]
tree = ET.parse(path)
root = tree.getroot()
matched = False
for interface in root.findall(".//interface"):
    mac_node = interface.find("mac")
    if mac_node is None or mac_node.attrib.get("address", "").lower() != mac:
        continue
    matched = True
    interface.set("type", "bridge")
    source = interface.find("source")
    if source is None:
        source = ET.Element("source")
        mac_index = list(interface).index(mac_node)
        interface.insert(mac_index + 1, source)
    else:
        source.attrib.clear()
    source.set("bridge", bridge)
if not matched:
    raise SystemExit(f"no interface with MAC {mac} in persistent domain XML")
tree.write(path, encoding="unicode")
PY
    then
        rm -f "$xml_file"
        die "Could not update the persistent hub primary interface to ${FABRIC_BRIDGE}"
    fi
    if ! virsh define "$xml_file" >/dev/null; then
        rm -f "$xml_file"
        die "Could not persist the hub primary interface on ${FABRIC_BRIDGE}"
    fi
    rm -f "$xml_file"

    # Configure the hub static primary address while the old libvirt network
    # still supplies host access to the API. The fabric net-node already owns
    # the fabric default gateway before the tap is moved off the old bridge.
    hub_node_exec sh -c '
set -eu
address="$1"
gateway="$2"
con="$(nmcli -t -f NAME,DEVICE connection show | awk -F: -v d="br-ex" "$2 == d { print $1; exit }")"
if [ -n "$con" ]; then
  nmcli connection modify "$con" ipv4.method manual ipv4.addresses "${address}/24" \
    ipv4.gateway "$gateway" ipv4.never-default no ipv4.ignore-auto-dns yes \
    ipv4.ignore-auto-routes no ipv4.dns "$address" >/dev/null
fi
cat >/etc/NetworkManager/system-connections/osac-fabric-primary.nmconnection <<EOF
[connection]
id=osac-fabric-primary
uuid=6f0f2a26-6c3f-4e43-9b6a-000000000162
type=ethernet
interface-name=enp1s0
autoconnect=true
autoconnect-priority=100
autoconnect-retries=0

[ethernet]
mtu=1500

[ipv4]
method=manual
address1=${address}/24
gateway=${gateway}
dns=${address};
ignore-auto-dns=true
may-fail=false

[ipv6]
addr-gen-mode=default
method=disabled
EOF
chmod 0600 /etc/NetworkManager/system-connections/osac-fabric-primary.nmconnection
ip addr replace "${address}/24" dev br-ex
ip route show default dev br-ex 2>/dev/null | while read -r route; do
  [ -n "$route" ] || continue
  ip route del $route 2>/dev/null || true
done
ip route replace default via "$gateway" dev br-ex metric 50
for old_dev in enp2s0 enp6s0; do
  ip route show default dev "$old_dev" 2>/dev/null | while read -r route; do
    [ -n "$route" ] || continue
    ip route del $route 2>/dev/null || true
  done
done
ip -o -4 addr show dev br-ex | grep -Fqw "${address}/24"
' sh "$HUB_PRIMARY_ADDRESS" "$HUB_FABRIC_GATEWAY" \
        || die "Could not configure the hub primary network on the fabric"

    info "Moving hub primary OVN uplink ${primary_if} onto the fabric bridge ${FABRIC_BRIDGE}..."
    primary_master="$(ip -o link show dev "$primary_if" 2>/dev/null | sed -n 's/.* master \([^ ]*\).*/\1/p')"
    if [[ "$primary_master" != "$FABRIC_BRIDGE" ]]; then
        sudo ip link set dev "$primary_if" nomaster 2>/dev/null || true
        sudo ip link set dev "$primary_if" master "$FABRIC_BRIDGE" \
            || die "Could not move hub primary interface ${primary_if} onto ${FABRIC_BRIDGE}"
        sudo ip link set dev "$primary_if" up
    fi
    if [[ -n "$old_bridge" ]]; then
        sudo ip addr del "${HUB_PRIMARY_GW}/24" dev "$old_bridge" 2>/dev/null || true
    fi
    virsh net-destroy "$MGMT_LIBVIRT_NET" >/dev/null 2>&1 || true
    virsh net-destroy "$SECONDARY_LIBVIRT_NET" >/dev/null 2>&1 || true
    local reachable=false attempt
    for ((attempt = 1; attempt <= 15; attempt++)); do
        if ping -c1 -W1 "$HUB_PRIMARY_ADDRESS" >/dev/null 2>&1; then
            reachable=true
            break
        fi
        sleep 1
    done
    [[ "$reachable" == true ]] \
        || die "The hub primary address ${HUB_PRIMARY_ADDRESS} is unreachable on ${FABRIC_BRIDGE}"
    hub_node_exec sh -c '
set -eu
address="$1"
gateway="$2"
ip -o -4 addr show dev br-ex | grep -Fqw "${address}/24"
for old_dev in enp2s0 enp6s0; do
  if ip route show default dev "$old_dev" | grep -q .; then
    echo "hub default route unexpectedly uses ${old_dev}" >&2
    exit 1
  fi
done
defaults="$(ip route show default)"
count="$(printf "%s\n" "$defaults" | grep -c . || true)"
if [ "$count" != 1 ] || ! printf "%s\n" "$defaults" | grep -Fq "via ${gateway} dev br-ex"; then
  echo "hub default route is not exclusively via fabric gateway ${gateway} on br-ex: ${defaults}" >&2
  exit 1
fi
' sh "$HUB_PRIMARY_ADDRESS" "$HUB_FABRIC_GATEWAY" \
        || die "Could not verify the hub primary network on the fabric"
}
ensure_netnode_hub_gateway() {
    docker exec "$CONTAINERLAB_NET_NODE" sh -c '
set -eu
gateway="$1"
hub_cidr="$2"
hub_addr="$3"
admin_cidr="$4"
admin_netnode="$5"
switch1="$6"
switch2="$7"
ssh_port="$8"
fabric_cidr="$9"
ip link set eth1 up
ip addr add "${gateway}/24" dev eth1 2>/dev/null || true
sysctl -w net.ipv4.ip_forward=1 >/dev/null
# Translate hub-primary egress on the net-node; admin-path translation is
# handled by the interface-specific rule below.
if ! iptables -t nat -C POSTROUTING -s "$hub_cidr" ! -d "$hub_cidr" -j MASQUERADE >/dev/null 2>&1; then
  iptables -t nat -I POSTROUTING 1 -s "$hub_cidr" ! -d "$hub_cidr" -j MASQUERADE
fi
# Provisioning traffic crosses the host fabric bridge before returning through
# the outer lab edge, so translate it on the net-node before it reaches the host.
if ! iptables -t nat -C POSTROUTING -s "$fabric_cidr" -o eth2 -j MASQUERADE >/dev/null 2>&1; then
  iptables -t nat -I POSTROUTING 1 -s "$fabric_cidr" -o eth2 -j MASQUERADE
fi
iptables -N OSAC-ADMIN-ROUTE >/dev/null 2>&1 || true
iptables -F OSAC-ADMIN-ROUTE
iptables -A OSAC-ADMIN-ROUTE -i eth0 -o eth1 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
iptables -A OSAC-ADMIN-ROUTE -i eth1 -o eth0 -s "${hub_addr}/32" -d "${switch1}/32" -p tcp --dport 22 -j ACCEPT
iptables -A OSAC-ADMIN-ROUTE -i eth1 -o eth0 -s "${hub_addr}/32" -d "${switch2}/32" -p tcp --dport 22 -j ACCEPT
iptables -A OSAC-ADMIN-ROUTE -j RETURN
while iptables -C FORWARD -j OSAC-ADMIN-ROUTE >/dev/null 2>&1; do
  iptables -D FORWARD -j OSAC-ADMIN-ROUTE
done
iptables -I FORWARD 1 -j OSAC-ADMIN-ROUTE
# Allow the hub OSAC address to reach the net-node admin SSH listener via the fabric gateway.
while iptables -C INPUT -i eth1 -s "${hub_addr}/32" -d "${admin_netnode}/32" -p tcp --dport "$ssh_port" -j ACCEPT >/dev/null 2>&1; do
  iptables -D INPUT -i eth1 -s "${hub_addr}/32" -d "${admin_netnode}/32" -p tcp --dport "$ssh_port" -j ACCEPT
done
iptables -I INPUT 1 -i eth1 -s "${hub_addr}/32" -d "${admin_netnode}/32" -p tcp --dport "$ssh_port" -j ACCEPT
while iptables -C INPUT -d "$hub_cidr" -i eth1 -j DROP >/dev/null 2>&1; do
  iptables -D INPUT -d "$hub_cidr" -i eth1 -j DROP
done
' sh "$HUB_FABRIC_GATEWAY" "$HUB_PRIMARY_CIDR" "$HUB_PRIMARY_ADDRESS" "$MGMT_CIDR" "$ADMIN_NETNODE_ADDRESS" "$ADMIN_SWITCH_ONE_ADDRESS" "$ADMIN_SWITCH_TWO_ADDRESS" "$ADMIN_NETNODE_SSH_PORT" "$FABRIC_SUBNET" \
        || die "Could not configure the net-node fabric gateway and admin forwarding path"
}

ensure_aap_ssh_key() {
    local secret_json key_file annotation patch_file
    secret_json="$(oc get secret "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" -o json)" \
        || die "AAP networking Secret is missing after OSAC installation"
    key_file="$TEMP_DIR/agentless-net-id_ed25519"
    SSH_PUBLIC_KEY_FILE="$TEMP_DIR/agentless-net-id_ed25519.pub"
    annotation="$(jq -r --arg key "$AAP_SSH_KEY_SECRET_ANNOTATION" \
        '.metadata.annotations[$key] // ""' <<<"$secret_json")"
    if jq -e --arg key "$AAP_SSH_KEY_SECRET_KEY" '.data | has($key)' \
        <<<"$secret_json" >/dev/null; then
        SSH_KEY_EXPECTED_BASE64="$(jq -r --arg key "$AAP_SSH_KEY_SECRET_KEY" \
            '.data[$key]' <<<"$secret_json")"
        printf '%s' "$SSH_KEY_EXPECTED_BASE64" \
            | base64 -d >"$key_file"
        chmod 0600 "$key_file"
        if [[ "$annotation" == OSAC-5529 ]]; then
            SSH_KEY_CREATED_BY_RUN=true
            SSH_KEY_ORIGINAL_ANNOTATION=""
        fi
    else
        [[ -z "$annotation" || "$annotation" == OSAC-5529 ]] \
            || die "Refusing to replace pre-existing AAP SSH-key ownership metadata"
        SSH_KEY_ORIGINAL_ANNOTATION="$annotation"
        info "Creating an ephemeral SSH key for the Containerlab network node..."
        ssh-keygen -q -t ed25519 -N '' -C osac-5529-netnode -f "$key_file"
        patch_file="$TEMP_DIR/aap-networking-key-patch.json"
        python3 - "$key_file" "$AAP_SSH_KEY_SECRET_KEY" \
            "$AAP_SSH_KEY_SECRET_ANNOTATION" "$SSH_KEY_ORIGINAL_ANNOTATION" \
            "$patch_file" <<'PY'
import base64
import json
import pathlib
import sys

key_path, data_key, annotation_key, original_annotation, patch_path = sys.argv[1:]
key = pathlib.Path(key_path).read_bytes()
payload = {"data": {data_key: base64.b64encode(key).decode("ascii")}}
if not original_annotation:
    payload["metadata"] = {"annotations": {annotation_key: "OSAC-5529"}}
pathlib.Path(patch_path).write_text(json.dumps(payload))
PY
        SSH_KEY_EXPECTED_BASE64="$(base64 -w0 "$key_file")"
        SSH_KEY_CREATED_BY_RUN=true
        oc patch secret "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" \
            --type=merge --patch-file="$patch_file" >/dev/null
    fi
    ssh-keygen -y -f "$key_file" >"$SSH_PUBLIC_KEY_FILE"
    chmod 0600 "$key_file" "$SSH_PUBLIC_KEY_FILE"
    SSH_PRIVATE_KEY_FILE="$key_file"
}

ensure_cumulus_admin_identity() {
    local key_dir key_mode dir_mode public_key existing_switch
    key_dir="$(dirname "$CUMULUS_LAB_ADMIN_KEY")"
    if [[ ! -s "$CUMULUS_LAB_ADMIN_KEY" ]]; then
        for existing_switch in "${CONTAINERLAB_PREFIX}-leaf-1" "${CONTAINERLAB_PREFIX}-leaf-2"; do
            if docker inspect "$existing_switch" >/dev/null 2>&1; then
                die "Cumulus admin key is missing while $existing_switch exists; set CUMULUS_LAB_ADMIN_KEY to its original key or recover the guest before continuing"
            fi
        done
        mkdir -p -- "$key_dir"
        chmod 0700 "$key_dir"
        ssh-keygen -q -t ed25519 -N '' -C osac-agentless-lab-admin -f "$CUMULUS_LAB_ADMIN_KEY"
        chmod 0600 "$CUMULUS_LAB_ADMIN_KEY"
    fi
    [[ -f "$CUMULUS_LAB_ADMIN_KEY" && ! -L "$CUMULUS_LAB_ADMIN_KEY" ]] \
        || die "CUMULUS_LAB_ADMIN_KEY must be a regular private-key file"
    [[ -d "$key_dir" && ! -L "$key_dir" ]] \
        || die "The CUMULUS_LAB_ADMIN_KEY parent must be a regular directory"
    dir_mode="$(stat -c '%a' "$key_dir")" \
        || die "Could not inspect the CUMULUS_LAB_ADMIN_KEY parent directory"
    [[ "$dir_mode" =~ ^[0-7]{3,4}$ ]] \
        || die "Could not parse the CUMULUS_LAB_ADMIN_KEY parent permissions"
    (( (8#$dir_mode & 077) == 0 )) \
        || die "The CUMULUS_LAB_ADMIN_KEY parent directory must not be accessible by group or other users"
    key_mode="$(stat -c '%a' "$CUMULUS_LAB_ADMIN_KEY")" \
        || die "Could not inspect CUMULUS_LAB_ADMIN_KEY permissions"
    [[ "$key_mode" =~ ^[0-7]{3,4}$ ]] \
        || die "Could not parse CUMULUS_LAB_ADMIN_KEY permissions"
    (( (8#$key_mode & 077) == 0 )) \
        || die "CUMULUS_LAB_ADMIN_KEY must not be accessible by group or other users"
    public_key="$(ssh-keygen -y -f "$CUMULUS_LAB_ADMIN_KEY" 2>/dev/null)" \
        || die "Could not read CUMULUS_LAB_ADMIN_KEY; encrypted or invalid keys are unsupported"
    CUMULUS_ADMIN_PUBLIC_KEY_FILE="$TEMP_DIR/cumulus-admin.pub"
    printf '%s\n' "$public_key" >"$CUMULUS_ADMIN_PUBLIC_KEY_FILE"
    chmod 0600 "$CUMULUS_ADMIN_PUBLIC_KEY_FILE"
}

prepare_cumulus_startup_config() {
    [[ -s "$CUMULUS_ADMIN_PUBLIC_KEY_FILE" ]] \
        || die "Cumulus administrator public key is unavailable for startup configuration"
    CUMULUS_STARTUP_CONFIG="$TEMP_DIR/cumulus-startup.cfg"
    python3 - "$CUMULUS_ADMIN_PUBLIC_KEY_FILE" "$CUMULUS_STARTUP_CONFIG" <<'PY'
import pathlib
import shlex
import sys

public_key = pathlib.Path(sys.argv[1]).read_text().strip()
key_literal = shlex.quote(public_key)
commands = [
    "install -d -m 0700 /home/cumulus/.ssh",
    "touch /home/cumulus/.ssh/authorized_keys",
    f"grep -Fqx -- {key_literal} /home/cumulus/.ssh/authorized_keys || printf '%s\\n' {key_literal} >> /home/cumulus/.ssh/authorized_keys",
    "chmod 0600 /home/cumulus/.ssh/authorized_keys",
]
pathlib.Path(sys.argv[2]).write_text("\n".join(commands) + "\n")
PY
    chmod 0600 "$CUMULUS_STARTUP_CONFIG"
}

write_cumulus_ssh_config() {
    local provider_key="${SSH_PRIVATE_KEY_FILE:-}"
    local known_hosts_file="${TEMP_DIR}/known_hosts"
    [[ ! -L "$CUMULUS_SSH_CONFIG_FILE" ]] \
        || die "Cumulus SSH config path must not be a symlink: $CUMULUS_SSH_CONFIG_FILE"
    [[ ! -e "$CUMULUS_SSH_CONFIG_FILE" || -f "$CUMULUS_SSH_CONFIG_FILE" ]] \
        || die "Cumulus SSH config path is not a regular file: $CUMULUS_SSH_CONFIG_FILE"
    mkdir -p -- "$(dirname "$CUMULUS_SSH_CONFIG_FILE")"
    chmod 0700 "$(dirname "$CUMULUS_SSH_CONFIG_FILE")"
    python3 - "$SWITCH_MANIFEST_FILE" "$CONTAINERLAB_PREFIX" \
        "$CUMULUS_LAB_ADMIN_KEY" "$provider_key" "$known_hosts_file" \
        "$CUMULUS_SSH_CONFIG_FILE" <<'PY'
import json
import pathlib
import sys

manifest_path, prefix, admin_key, provider_key, known_hosts, output_path = sys.argv[1:]
manifest = json.loads(pathlib.Path(manifest_path).read_text())
if not isinstance(manifest, dict) or not isinstance(manifest.get("switches"), list):
    raise SystemExit("switch manifest must contain a switches array")

def config_value(value):
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'

lines = []
for switch in manifest["switches"]:
    name = switch["name"]
    expected_prefix = prefix + "-"
    if not name.startswith(expected_prefix):
        raise SystemExit(f"switch name does not match Containerlab topology: {name}")
    node = name[len(expected_prefix):]
    if node not in ("leaf-1", "leaf-2"):
        raise SystemExit(f"unsupported Cumulus switch alias: {node}")
    for identity, key_path in (("admin", admin_key), ("provider", provider_key)):
        if identity == "provider" and not key_path:
            continue
        alias = f"osac-agentless-{node}-{identity}"
        lines.extend(
            [
                f"Host {alias}",
                f"  HostName {switch['ansible_host']}",
                f"  User {switch['ansible_user']}",
                f"  Port {switch['ansible_port']}",
                f"  IdentityFile {config_value(key_path)}",
                "  IdentitiesOnly yes",
                "  BatchMode yes",
                "  ConnectTimeout 5",
                "  StrictHostKeyChecking accept-new",
                f"  UserKnownHostsFile {config_value(known_hosts)}",
                "  LogLevel ERROR",
                "",
            ]
        )
path = pathlib.Path(output_path)
path.write_text("\n".join(lines))
path.chmod(0o600)
PY
    chmod 0600 "$CUMULUS_SSH_CONFIG_FILE"
    CUMULUS_SSH_CONFIG_CREATED_BY_RUN=true
}

switch_ssh() {
    local identity="$1" use_sudo="$2" switch="$3" node alias remote_command
    shift 3
    node="${switch#${CONTAINERLAB_PREFIX}-}"
    [[ "$node" == leaf-1 || "$node" == leaf-2 ]] \
        || die "Unknown Cumulus guest in switch manifest: $switch"
    alias="osac-agentless-${node}-${identity}"
    remote_command="$(python3 - "$use_sudo" "$@" <<'PY'
import shlex
import sys

use_sudo = sys.argv[1] == "true"
args = sys.argv[2:]
if not args:
    raise SystemExit("switch command is empty")
if use_sudo:
    args = ["sudo", "-n", *args]
print(" ".join(shlex.quote(arg) for arg in args))
PY
)" || return 1
    [[ -n "$remote_command" ]] || return 1
    ssh -F "$CUMULUS_SSH_CONFIG_FILE" "$alias" "$remote_command" </dev/null
}

switch_exec() {
    local switch="$1"
    shift
    switch_ssh provider true "$switch" "$@"
}

switch_provider_user_exec() {
    local switch="$1"
    shift
    switch_ssh provider false "$switch" "$@"
}

switch_admin_exec() {
    local switch="$1"
    shift
    switch_ssh admin true "$switch" "$@"
}

switch_admin_user_exec() {
    local switch="$1"
    shift
    switch_ssh admin false "$switch" "$@"
}

switch_nvue_diff() {
    local identity="$1" switch="$2" output="" status=0
    case "$identity" in
        admin)
            if output="$(switch_admin_user_exec "$switch" nv config diff --output commands)"; then
                status=0
            else
                status=$?
            fi
            ;;
        provider)
            if output="$(switch_exec "$switch" nv config diff --output commands)"; then
                status=0
            else
                status=$?
            fi
            ;;
        *) return 2 ;;
    esac
    if [[ -n "$output" ]]; then
        printf '%s' "$output"
        return 0
    fi
    return "$status"
}

assert_provider_key_survived() {
    local context="$1" target_switch="${2:-}" switch key_config found_target=false
    while IFS= read -r switch; do
        [[ -n "$switch" ]] || continue
        [[ -z "$target_switch" || "$switch" == "$target_switch" ]] || continue
        [[ "$switch" != "$target_switch" ]] || found_target=true
        info "Provider-key checkpoint after ${context}: inspecting ${switch}."
        key_config="$(switch_admin_user_exec "$switch" nv show system aaa user cumulus ssh authorized-key --output json)" \
            || die "Could not inspect the provider NVUE key after ${context} on ${switch}"
        jq -e --arg id "$PROVIDER_NVUE_KEY_ID" 'has($id)' <<<"$key_config" >/dev/null \
            || die "Per-run provider NVUE key disappeared after ${context} on ${switch}"
        switch_provider_user_exec "$switch" sudo -n true \
            || die "Per-run provider SSH failed after ${context} on ${switch}"
        info "Provider-key checkpoint after ${context} passed on ${switch}."
    done < <(jq -r '.switches[].name' "$SWITCH_MANIFEST_FILE")
    if [[ -n "$target_switch" ]]; then
        [[ "$found_target" == true ]] \
            || die "Provider-key checkpoint target ${target_switch} is not in the switch manifest"
        info "Per-run provider key remains available on ${target_switch} after ${context}."
    else
        info "Per-run provider key remains available on all switches after ${context}."
    fi
}

ensure_containerlab_net_node() {
    local node_state existing_names
    [[ -f "$CONTAINERLAB_TOPOLOGY" && -f "$CONTAINERLAB_INVENTORY" \
        && -f "$CONTAINERLAB_CONFIGURE_PLAYBOOK" ]] \
        || die "A repository-owned Containerlab topology, inventory, or trunk playbook is missing"
    resolve_mgmt_network
    if docker inspect "$CONTAINERLAB_NET_NODE" >/dev/null 2>&1; then
        node_state="$(docker inspect -f '{{.State.Running}}' "$CONTAINERLAB_NET_NODE")"
        [[ "$node_state" == true ]] \
            || die "The Containerlab network node exists but is stopped; refusing to modify a partial lab"
        # The topology name is fixed, so only one lab can own it. Reusing the
        # network node of another clone would point this run's provider
        # inventory at addresses the running fabric does not have.
        local management_addresses
        management_addresses="$(docker exec "$CONTAINERLAB_NET_NODE" \
            ip -o -4 addr show 2>/dev/null | awk '{print $4}')"
        grep -qw "${MGMT_PREFIX}.30" <<<"${management_addresses//\// }" \
            || die "The running Containerlab topology belongs to another lab (network node addresses: ${management_addresses:-none}, expected ${MGMT_PREFIX}.30). Tear that lab down before running the CaaS profile."
        ensure_containerlab_switches
        assert_containerlab_switch_images
        info "Reusing the running Containerlab network node."
        return 0
    fi
    existing_names="$(docker ps -a --format '{{.Names}}' | awk -v prefix="$CONTAINERLAB_PREFIX-" 'index($0, prefix) == 1')"
    [[ -z "$existing_names" ]] \
        || die "A partial Containerlab topology exists without its network node; refusing to redeploy it"
    info "Deploying the repository Containerlab topology on the existing SNO management bridge..."
    sudo env \
        "ADMIN_NETWORK=$ADMIN_NETWORK" \
        "MGMT_BRIDGE=$MGMT_BRIDGE" \
        "MGMT_CIDR=$MGMT_CIDR" \
        "MGMT_GW=$MGMT_GW" \
        "MGMT_PREFIX=$MGMT_PREFIX" \
        "CUMULUS_VX_IMAGE=$CUMULUS_VX_IMAGE" \
        "CUMULUS_STARTUP_CONFIG=$CUMULUS_STARTUP_CONFIG" \
        "$CONTAINERLAB" deploy -t "$CONTAINERLAB_TOPOLOGY"
    for ((attempt = 1; attempt <= 60; attempt++)); do
        if docker inspect "$CONTAINERLAB_NET_NODE" >/dev/null 2>&1; then
            node_state="$(docker inspect -f '{{.State.Running}}' "$CONTAINERLAB_NET_NODE")"
            [[ "$node_state" == true ]] && return 0
        fi
        sleep 2
    done
    die "Containerlab deployment did not start the network node"
}

restore_netnode_download_network() {
    [[ "$NETNODE_DOCKER_BRIDGE_ATTACHED_BY_RUN" == true ]] || return 0
    docker network disconnect bridge "$CONTAINERLAB_NET_NODE" >/dev/null \
        || return 1
    NETNODE_DOCKER_BRIDGE_ATTACHED_BY_RUN=false
}

prepare_containerlab_net_node() {
    local public_key authorized_exists package_log bridge_status original_default
    local -a provider_packages=(iptables iproute2 python3 openssh sudo conntrack-tools procps iputils dnsmasq supervisor)
    if [[ "$SUITE_USES_EXTERNAL_ROUTING" == true ]]; then
        provider_packages+=(frr frr-openrc openrc)
    fi
    ensure_aap_ssh_key
    if [[ "$CLEANUP_MODE" == true ]]; then
        info "Checking existing provider tools and preparing temporary SSH access on the network node..."
        docker exec "$CONTAINERLAB_NET_NODE" sh -c \
            'for tool in iptables ip python3 sshd sudo conntrack dnsmasq supervisorctl; do command -v "$tool" >/dev/null || exit 1; done' \
            || die "The existing Containerlab network node lacks provider cleanup tools; cleanup will not install packages"
        if [[ "$SUITE_USES_EXTERNAL_ROUTING" == true ]]; then
            docker exec "$CONTAINERLAB_NET_NODE" sh -c \
                'for tool in vtysh rc-service pgrep; do command -v "$tool" >/dev/null || exit 1; done; test -x /etc/init.d/frr; test -f /etc/frr/daemons' \
                || die "The network node lacks FRR; cleanup will not install packages"
        fi
    else
        info "Installing provider tools and key-only SSH access on the Containerlab network node..."
        package_log="$TEMP_DIR/containerlab-package-install.log"
        if ! docker exec "$CONTAINERLAB_NET_NODE" apk add --no-cache \
            "${provider_packages[@]}" >"$package_log" 2>&1; then
            info "The isolated Containerlab network has no package-repository egress; retrying through the Docker bridge."
            bridge_status="$(docker inspect -f '{{if index .NetworkSettings.Networks "bridge"}}true{{else}}false{{end}}' "$CONTAINERLAB_NET_NODE")" \
                || die "Could not inspect the Containerlab node network attachments"
            original_default="$(docker exec "$CONTAINERLAB_NET_NODE" sh -c 'ip route show default | head -n 1' 2>/dev/null || true)"
            if [[ "$bridge_status" != true ]]; then
                docker network connect \
                    --driver-opt=com.docker.network.endpoint.ifname=net-download \
                    bridge "$CONTAINERLAB_NET_NODE" >/dev/null \
                    || die "Could not temporarily connect the test network node to the Docker bridge"
                NETNODE_DOCKER_BRIDGE_ATTACHED_BY_RUN=true
            fi
            if ! docker exec "$CONTAINERLAB_NET_NODE" ip route replace default via 172.17.0.1 dev net-download >/dev/null; then
                if [[ -n "$original_default" ]]; then
                    docker exec "$CONTAINERLAB_NET_NODE" sh -c 'ip route replace $1' sh "$original_default" >/dev/null 2>&1 || true
                fi
                restore_netnode_download_network || true
                die "Could not route temporary package downloads through the Docker bridge"
            fi
            if ! docker exec "$CONTAINERLAB_NET_NODE" apk add --no-cache \
                "${provider_packages[@]}" >"$package_log" 2>&1; then
                if [[ -n "$original_default" ]]; then
                    docker exec "$CONTAINERLAB_NET_NODE" sh -c 'ip route replace $1' sh "$original_default" >/dev/null 2>&1 || true
                else
                    docker exec "$CONTAINERLAB_NET_NODE" ip route del default dev net-download >/dev/null 2>&1 || true
                fi
                tail -n 20 "$package_log" >&2
                restore_netnode_download_network || true
                die "Could not install the AgentlessNet provider prerequisites on the Containerlab network node"
            fi
            if [[ -n "$original_default" ]]; then
                docker exec "$CONTAINERLAB_NET_NODE" sh -c 'ip route replace $1' sh "$original_default" >/dev/null 2>&1 \
                    || die "Could not restore the network node default route"
            else
                docker exec "$CONTAINERLAB_NET_NODE" ip route del default dev net-download >/dev/null 2>&1 || true
            fi
            restore_netnode_download_network \
                || die "Could not disconnect the temporary Docker bridge from the Containerlab network node"
        fi
    fi
    if [[ "$SUITE_USES_EXTERNAL_ROUTING" == true ]]; then
        prepare_containerlab_frr
    fi
    CONTAINERLAB_ACCESS_CONFIGURED=true
    if docker exec "$CONTAINERLAB_NET_NODE" test -f /etc/sudoers.d/osac-agentless-net; then
        if docker exec "$CONTAINERLAB_NET_NODE" grep -Fxq '# OSAC-5529 temporary provider access' /etc/sudoers.d/osac-agentless-net; then
            NETNODE_SUDOERS_CREATED_BY_RUN=true
        else
            die "The Containerlab network node already has an unrelated sudoers file at the task path"
        fi
    else
        NETNODE_SUDOERS_CREATED_BY_RUN=true
        docker exec -i "$CONTAINERLAB_NET_NODE" sh -s <<'SH'
set -eu
printf '%s\n' '# OSAC-5529 temporary provider access' 'root ALL=(ALL) NOPASSWD: ALL' >/etc/sudoers.d/osac-agentless-net
chmod 0440 /etc/sudoers.d/osac-agentless-net
visudo -cf /etc/sudoers.d/osac-agentless-net >/dev/null
SH
    fi
    NETNODE_SSHD_CREATED_BY_RUN=true
    docker exec -i "$CONTAINERLAB_NET_NODE" sh -s <<'SH'
set -eu
mkdir -p /root/.ssh
chmod 0700 /root/.ssh
ssh-keygen -A >/dev/null 2>&1
if [ -s /run/sshd-osac-5529.pid ]; then
    kill "$(cat /run/sshd-osac-5529.pid)" >/dev/null 2>&1 || true
    rm -f /run/sshd-osac-5529.pid
fi
/usr/sbin/sshd -t -p 2222 \
    -o PermitRootLogin=prohibit-password \
    -o PasswordAuthentication=no \
    -o PubkeyAuthentication=yes \
    -o AuthorizedKeysFile=/root/.ssh/authorized_keys \
    -o PidFile=/run/sshd-osac-5529.pid
/usr/sbin/sshd -p 2222 \
    -o PermitRootLogin=prohibit-password \
    -o PasswordAuthentication=no \
    -o PubkeyAuthentication=yes \
    -o AuthorizedKeysFile=/root/.ssh/authorized_keys \
    -o PidFile=/run/sshd-osac-5529.pid
SH
    public_key="$(<"$SSH_PUBLIC_KEY_FILE")"
    if docker exec "$CONTAINERLAB_NET_NODE" sh -c 'test -f /root/.ssh/authorized_keys'; then
        SSH_AUTHORIZED_KEYS_EXISTED=true
    fi
    authorized_exists=false
    if docker exec "$CONTAINERLAB_NET_NODE" sh -c \
        'test -f /root/.ssh/authorized_keys && grep -Fxq "$1" /root/.ssh/authorized_keys' \
        sh "$public_key"; then
        authorized_exists=true
    else
        SSH_PUBLIC_KEY_INSTALLED_BY_RUN=true
        docker exec -i "$CONTAINERLAB_NET_NODE" sh -c \
            'cat >>/root/.ssh/authorized_keys' <"$SSH_PUBLIC_KEY_FILE"
    fi
    docker exec "$CONTAINERLAB_NET_NODE" chmod 0600 /root/.ssh/authorized_keys
    if [[ "$SSH_KEY_CREATED_BY_RUN" == true && "$authorized_exists" == true ]]; then
        SSH_PUBLIC_KEY_INSTALLED_BY_RUN=true
    fi
    chmod 0600 "$SSH_PUBLIC_KEY_FILE"
    if ! ssh -i "$SSH_PRIVATE_KEY_FILE" \
        -o BatchMode=yes \
        -o IdentitiesOnly=yes \
        -o StrictHostKeyChecking=accept-new \
        -o "UserKnownHostsFile=$TEMP_DIR/known_hosts" \
        -o ConnectTimeout=5 \
        -p 2222 \
        "$AGENTLESS_NET_USER@$AGENTLESS_NET_HOST" \
        'sudo -n true && python3 --version >/dev/null && ip -Version >/dev/null && iptables --version >/dev/null && conntrack --version >/dev/null 2>&1' \
        >/dev/null 2>&1; then
        die "Key-based SSH or required provider tools are unavailable on the Containerlab network node"
    fi
    info "Containerlab network node is reachable with the isolated provider SSH key."
}

prepare_containerlab_frr() {
    info "Preparing local FRR static-route support on the Containerlab network node..."
    docker exec -i "$CONTAINERLAB_NET_NODE" sh -s <<'SH'
set -eu
mkdir -p /run/openrc
touch /run/openrc/softlevel
for daemon in zebra staticd; do
    if grep -q "^${daemon}=" /etc/frr/daemons; then
        sed -i "s/^${daemon}=.*/${daemon}=yes/" /etc/frr/daemons
    else
        printf '%s=yes\n' "$daemon" >>/etc/frr/daemons
    fi
    config="/etc/frr/${daemon}.conf"
    if [ ! -e "$config" ]; then
        : >"$config"
    fi
    chown frr:frr "$config"
    chmod 0640 "$config"
done
SH
    if ! docker exec "$CONTAINERLAB_NET_NODE" sh -c \
        'pgrep -x zebra >/dev/null && pgrep -x staticd >/dev/null && vtysh -c "show running-config" >/dev/null 2>&1'; then
        docker exec "$CONTAINERLAB_NET_NODE" /usr/lib/frr/frrinit.sh start \
            || die "Could not start FRR on the Containerlab network node"
    fi
    docker exec "$CONTAINERLAB_NET_NODE" sh -c \
        'pgrep -x zebra >/dev/null && pgrep -x staticd >/dev/null && vtysh -c "show running-config" >/dev/null 2>&1' \
        || die "FRR did not expose a working zebra/staticd vtysh session on the Containerlab network node"
    info "Local FRR zebra/staticd and vtysh are ready on the Containerlab network node."
}

prepare_containerlab_dhcp_supervisor() {
    if docker exec "$CONTAINERLAB_NET_NODE" test -f /etc/agentless-net/supervisord.conf; then
        if docker exec "$CONTAINERLAB_NET_NODE" grep -Fxq \
            '# OSAC-6752 temporary DHCP supervisor configuration' /etc/agentless-net/supervisord.conf; then
            SUPERVISOR_CONFIG_CREATED_BY_RUN=true
        elif ! docker exec "$CONTAINERLAB_NET_NODE" grep -Fxq \
            'files = /etc/agentless-net/supervisor.d/*.ini' /etc/agentless-net/supervisord.conf; then
            die "The existing AgentlessNet Supervisor configuration does not include its managed program directory"
        fi
    else
        docker exec -i "$CONTAINERLAB_NET_NODE" sh -s <<'SH'
set -eu
mkdir -p /etc/agentless-net/supervisor.d /run/agentless-net /var/log/agentless-net
chmod 0700 /etc/agentless-net /etc/agentless-net/supervisor.d /run/agentless-net /var/log/agentless-net
cat >/etc/agentless-net/supervisord.conf <<'CONF'
# OSAC-6752 temporary DHCP supervisor configuration
[unix_http_server]
file=/run/agentless-net/supervisor.sock
chmod=0600

[supervisord]
logfile=/var/log/agentless-net/supervisord.log
pidfile=/run/agentless-net/supervisord.pid
nodaemon=false

[rpcinterface:supervisor]
supervisor.rpcinterface_factory = supervisor.rpcinterface:make_main_rpcinterface

[supervisorctl]
serverurl=unix:///run/agentless-net/supervisor.sock

[include]
files = /etc/agentless-net/supervisor.d/*.ini
CONF
chmod 0600 /etc/agentless-net/supervisord.conf
SH
        SUPERVISOR_CONFIG_CREATED_BY_RUN=true
    fi

    if ! docker exec "$CONTAINERLAB_NET_NODE" supervisorctl \
        -c /etc/agentless-net/supervisord.conf pid >/dev/null 2>&1; then
        docker exec "$CONTAINERLAB_NET_NODE" supervisord \
            -c /etc/agentless-net/supervisord.conf
        SUPERVISOR_DAEMON_STARTED_BY_RUN=true
        for ((attempt = 1; attempt <= 30; attempt++)); do
            if docker exec "$CONTAINERLAB_NET_NODE" supervisorctl \
                -c /etc/agentless-net/supervisord.conf pid >/dev/null 2>&1; then
                break
            fi
            sleep 1
        done
        docker exec "$CONTAINERLAB_NET_NODE" supervisorctl \
            -c /etc/agentless-net/supervisord.conf pid >/dev/null 2>&1 \
            || die "AgentlessNet Supervisor did not start on the Containerlab network node"
    fi
}

ensure_containerlab_switches() {
    local switch
    jq -e '.switches | type == "array" and length > 0' "$SWITCH_MANIFEST_FILE" >/dev/null \
        || die "The local lab switch manifest is empty"
    while IFS= read -r switch; do
        [[ -n "$switch" ]] || continue
        docker inspect "$switch" >/dev/null 2>&1 \
            || die "Containerlab Cumulus switch $switch is missing"
        [[ "$(docker inspect -f '{{.State.Running}}' "$switch")" == true ]] \
            || die "Containerlab Cumulus switch $switch is stopped"
    done < <(jq -r '.switches[].name' "$SWITCH_MANIFEST_FILE")
}

assert_containerlab_switch_images() {
    local switch current_image current_image_id
    while IFS= read -r switch; do
        [[ -n "$switch" ]] || continue
        current_image="$(docker inspect -f '{{.Config.Image}}' "$switch")" \
            || die "Could not inspect the Containerlab switch image for $switch"
        [[ "$current_image" == "$CUMULUS_VX_IMAGE" ]] \
            || die "Containerlab switch $switch uses $current_image; expected $CUMULUS_VX_IMAGE. Migrate only leaf-1 and leaf-2 with the documented filtered Containerlab commands."
        current_image_id="$(docker inspect -f '{{.Image}}' "$switch")" \
            || die "Could not inspect the resolved Containerlab switch image ID for $switch"
        [[ "$current_image_id" == "$CUMULUS_IMAGE_ID" ]] \
            || die "Containerlab switch $switch runs image $current_image_id; expected $CUMULUS_IMAGE_ID. Migrate only leaf-1 and leaf-2 with the documented filtered Containerlab commands."
    done < <(jq -r '.switches[].name' "$SWITCH_MANIFEST_FILE")
}

wait_for_cumulus_guests() {
    local switch expected_address health guest_ready deadline next_report version mgmt_address pending_diff
    deadline=$((SECONDS + 1200))
    next_report=$((SECONDS + 60))
    ensure_containerlab_switches
    while IFS= read -r switch; do
        [[ -n "$switch" ]] || continue
        expected_address="$(jq -er --arg name "$switch" \
            '.switches[] | select(.name == $name) | .ansible_host' "$SWITCH_MANIFEST_FILE")" \
            || die "Could not resolve the management address for $switch"
        guest_ready=false
        while ((SECONDS < deadline)); do
            health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}missing{{end}}' "$switch" 2>/dev/null || true)"
            if [[ "$health" == healthy ]] \
                && switch_admin_user_exec "$switch" true >/dev/null 2>&1; then
                guest_ready=true
                break
            fi
            if ((SECONDS >= next_report)); then
                info "Waiting for Boxen guest $switch (health=$health)"
                next_report=$((SECONDS + 60))
            fi
            sleep 5
        done
        if [[ "$guest_ready" != true ]]; then
            printf 'ERROR: Boxen guest %s did not become healthy and SSH-ready within 20 minutes\n' "$switch" >&2
            docker logs --tail 100 "$switch" >&2 || true
            return 1
        fi

        version="$(switch_admin_user_exec "$switch" sh -c '. /etc/os-release; printf "%s" "$VERSION_ID"')" \
            || die "Could not read the guest release from $switch"
        [[ "$version" == "$CUMULUS_VERSION" ]] \
            || die "Cumulus guest $switch reports $version; expected $CUMULUS_VERSION"
        mgmt_address="$(switch_admin_user_exec "$switch" ip -4 -o addr show dev eth0 \
            | awk '{print $4}' | cut -d/ -f1)" \
            || die "Could not read the IPv4 management address from $switch"
        [[ "$mgmt_address" == "$expected_address" ]] \
            || die "Cumulus guest $switch has management address $mgmt_address; expected $expected_address"
        switch_admin_user_exec "$switch" sudo -n true \
            || die "Cumulus guest $switch does not have the required passwordless sudo baseline"
        switch_admin_user_exec "$switch" sh -c \
            'for port in swp1 swp2 swp3 swp4; do ip link show dev "$port" >/dev/null 2>&1 || exit 1; done' \
            || die "Cumulus guest $switch does not expose swp1 through swp4"
        pending_diff="$(switch_nvue_diff admin "$switch")" \
            || die "Could not inspect the pending NVUE candidate on $switch"
        [[ -z "$pending_diff" ]] \
            || die "Cumulus guest $switch has unapplied NVUE candidate changes before fabric setup"
        info "Boxen guest $switch is ready: Cumulus $version, management $mgmt_address, swp1-swp4 present."
    done < <(jq -r '.switches[].name' "$SWITCH_MANIFEST_FILE")
}

ensure_containerlab_admin_nvue_key() {
    local switch="$1" key_type key_data pending_diff key_config
    read -r key_type key_data _ <"$CUMULUS_ADMIN_PUBLIC_KEY_FILE" \
        || die "Could not parse the persistent Cumulus administrator public key"
    case "$key_type" in
        ssh-ed25519|ssh-rsa|ssh-dss|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521) ;;
        *) die "Unsupported Cumulus administrator SSH key type: ${key_type:-missing}" ;;
    esac
    [[ "$key_data" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] \
        || die "The persistent Cumulus administrator public key has an invalid payload"
    pending_diff="$(switch_nvue_diff admin "$switch")" \
        || die "Could not inspect pending NVUE changes on ${switch} before preserving admin access"
    [[ -z "$pending_diff" ]] \
        || die "Switch ${switch} has pending NVUE changes; refusing to apply administrator-key configuration"
    key_config="$(switch_admin_user_exec "$switch" nv show system aaa user cumulus ssh authorized-key --output json)" \
        || die "Could not inspect NVUE authorized keys on ${switch}"
    if jq -e --arg id "$CUMULUS_ADMIN_NVUE_KEY_ID" 'has($id)' \
        <<<"$key_config" >/dev/null; then
        jq -e --arg id "$CUMULUS_ADMIN_NVUE_KEY_ID" --arg type "$key_type" \
            '.[$id].type == $type' <<<"$key_config" >/dev/null \
            || die "NVUE administrator key ID ${CUMULUS_ADMIN_NVUE_KEY_ID} has a different key type on ${switch}"
        # NVUE redacts key literals in show output. This command already proves the saved admin identity is accepted.
        return 0
    fi

    switch_admin_user_exec "$switch" nv set system aaa user cumulus ssh authorized-key \
        "$CUMULUS_ADMIN_NVUE_KEY_ID" key "$key_data" \
        || die "Could not stage the persistent administrator SSH key in NVUE on ${switch}"
    switch_admin_user_exec "$switch" nv set system aaa user cumulus ssh authorized-key \
        "$CUMULUS_ADMIN_NVUE_KEY_ID" type "$key_type" \
        || die "Could not stage the persistent administrator SSH key type in NVUE on ${switch}"
    switch_admin_user_exec "$switch" nv config apply --assume-yes \
        || die "Could not apply the persistent administrator SSH key in NVUE on ${switch}"

    key_config="$(switch_admin_user_exec "$switch" nv show system aaa user cumulus ssh authorized-key --output json)" \
        || die "Could not verify the persistent administrator SSH key on ${switch}"
    jq -e --arg id "$CUMULUS_ADMIN_NVUE_KEY_ID" --arg type "$key_type" \
        '.[$id].type == $type' <<<"$key_config" >/dev/null \
        || die "NVUE did not retain the persistent administrator SSH key on ${switch}"
    switch_admin_user_exec "$switch" true \
        || die "The persistent administrator SSH key stopped working on ${switch} after NVUE apply"
}

assert_containerlab_admin_nvue_key() {
    local switch="$1" key_type key_config
    read -r key_type _ <"$CUMULUS_ADMIN_PUBLIC_KEY_FILE" \
        || die "Could not parse the persistent Cumulus administrator public key"
    key_config="$(switch_admin_user_exec "$switch" nv show system aaa user cumulus ssh authorized-key --output json)" \
        || die "Could not inspect NVUE authorized keys on ${switch}"
    jq -e --arg id "$CUMULUS_ADMIN_NVUE_KEY_ID" --arg type "$key_type" \
        '.[$id].type == $type' <<<"$key_config" >/dev/null \
        || die "The persistent administrator NVUE key is missing or different on ${switch}; cleanup will not modify it"
    switch_admin_user_exec "$switch" true \
        || die "The persistent administrator SSH key is not accepted on ${switch}"
}

discard_containerlab_stale_candidate() {
    local switch="$1" identity="${2:-admin}" pending_diff line attempt discarded=false
    # A pending NVUE revision that only stages per-run provider keys is runner
    # litter: an interrupted run can leave one behind, either removing its own
    # key or restoring the key set it saw when it started. Applying such a
    # revision reverts newer applied configuration, so discard it instead.
    # NVUE keeps one pending revision per identity, so the candidate must be
    # inspected and discarded as the identity that will check it. Staging
    # several commands leaves one pending revision per layer, so keep
    # detaching until nothing runner-owned remains.
    local stale_candidate_re='^nv (set|unset) system aaa user cumulus ssh authorized-key osac_e2e_(cleanup_)?[0-9]+(_[0-9]+)?( (key|type)( .*)?)?$'
    local nv_exec=switch_admin_user_exec
    [[ "$identity" == admin ]] || nv_exec=switch_exec
    for ((attempt = 1; attempt <= 64; attempt++)); do
        pending_diff="$(switch_nvue_diff "$identity" "$switch")" \
            || die "Could not inspect pending NVUE changes on ${switch} before discarding a stale candidate"
        if [[ -z "$pending_diff" ]]; then
            [[ "$discarded" == false ]] \
                || info "Discarded stale per-run NVUE provider-key candidates on ${switch}."
            return 0
        fi
        while IFS= read -r line; do
            line="${line%$'\r'}"
            [[ -z "$line" ]] && continue
            [[ "$line" =~ $stale_candidate_re ]] \
                || die "Switch ${switch} has unrelated pending NVUE changes; refusing to discard a provider-key candidate"
        done <<<"$pending_diff"
        "$nv_exec" "$switch" nv config detach \
            || die "Could not discard a stale NVUE provider-key candidate on ${switch}"
        discarded=true
    done
    die "Could not discard every stale NVUE provider-key candidate on ${switch}"
}

reclaim_containerlab_provider_keys() {
    local switch="$1" pending_diff key_config key changed=false
    local -a stale_keys=()
    discard_containerlab_stale_candidate "$switch"
    key_config="$(switch_admin_user_exec "$switch" nv show system aaa user cumulus ssh authorized-key --output json)" \
        || die "Could not inspect NVUE authorized keys on ${switch} while reclaiming stale provider keys"
    mapfile -t stale_keys < <(jq -r 'keys[] | select(startswith("osac_e2e_"))' <<<"$key_config")
    if [[ "${#stale_keys[@]}" -gt 0 ]]; then
        for key in "${stale_keys[@]}"; do
            [[ -n "$key" ]] || continue
            switch_admin_user_exec "$switch" nv unset system aaa user cumulus ssh authorized-key "$key" \
                || die "Could not stage removal of stale NVUE provider key ${key} on ${switch}"
        done
        switch_admin_user_exec "$switch" nv config apply --assume-yes \
            || die "Could not apply the stale provider-key cleanup on ${switch}"
        changed=true
        # An apply can leave an older pending revision reachable again, so the
        # candidate must be re-checked before the fabric preflight runs.
        discard_containerlab_stale_candidate "$switch"
        pending_diff="$(switch_nvue_diff admin "$switch")" \
            || die "Could not verify the stale provider-key cleanup on ${switch}"
        [[ -z "$pending_diff" ]] \
            || die "NVUE candidate changes remain on ${switch} after reclaiming stale provider keys"
    fi

    [[ "$changed" == true ]] || return 0
    key_config="$(switch_admin_user_exec "$switch" nv show system aaa user cumulus ssh authorized-key --output json)" \
        || die "Could not verify NVUE authorized keys on ${switch} after reclaiming stale provider keys"
    jq -e '[keys[] | select(startswith("osac_e2e_"))] | length == 0' <<<"$key_config" >/dev/null \
        || die "Stale per-run NVUE provider keys remain configured on ${switch}"
    info "Reclaimed stale per-run NVUE provider keys on ${switch}."
}

install_containerlab_switch_provider_key() {
    local switch="$1" key_type="$2" key_data="$3" pending_diff key_config
    info "Installing per-run provider NVUE key on ${switch}."
    pending_diff="$(switch_nvue_diff admin "$switch")" \
        || die "Could not inspect pending NVUE changes on ${switch} before adding the provider key"
    [[ -z "$pending_diff" ]] \
        || die "Switch ${switch} has pending NVUE changes; refusing to apply provider-key configuration"
    key_config="$(switch_admin_user_exec "$switch" nv show system aaa user cumulus ssh authorized-key --output json)" \
        || die "Could not inspect NVUE authorized keys on ${switch}"
    if jq -e --arg id "$PROVIDER_NVUE_KEY_ID" 'has($id)' <<<"$key_config" >/dev/null; then
        die "NVUE provider-key ID ${PROVIDER_NVUE_KEY_ID} already exists on ${switch}; preserving it"
    fi

    # Cumulus manages the cumulus account through NVUE, so direct authorized_keys edits are overwritten by nv config apply.
    SWITCH_NVUE_KEY_INSTALLED_BY_RUN["$switch"]=true
    switch_admin_user_exec "$switch" nv set system aaa user cumulus ssh authorized-key \
        "$PROVIDER_NVUE_KEY_ID" key "$key_data" \
        || die "Could not stage the provider SSH key in NVUE on ${switch}"
    switch_admin_user_exec "$switch" nv set system aaa user cumulus ssh authorized-key \
        "$PROVIDER_NVUE_KEY_ID" type "$key_type" \
        || die "Could not stage the provider SSH key type in NVUE on ${switch}"
    switch_admin_user_exec "$switch" nv config apply --assume-yes \
        || die "Could not apply the provider SSH key in NVUE on ${switch}"

    key_config="$(switch_admin_user_exec "$switch" nv show system aaa user cumulus ssh authorized-key --output json)" \
        || die "Could not verify the NVUE provider SSH key on ${switch}"
    jq -e --arg id "$PROVIDER_NVUE_KEY_ID" --arg type "$key_type" \
        '.[$id].type == $type' <<<"$key_config" >/dev/null \
        || die "NVUE did not retain the provider SSH key on ${switch}"
    info "Per-run provider NVUE key installation verified on ${switch}."
}

prepare_containerlab_switches() {
    local switch public_key admin_public_key ssh_output user provider_key_type provider_key_data
    [[ -f "$SSH_PUBLIC_KEY_FILE" ]] || die "The temporary AgentlessNet SSH public key is missing"
    public_key="$(<"$SSH_PUBLIC_KEY_FILE")"
    admin_public_key="$(<"$CUMULUS_ADMIN_PUBLIC_KEY_FILE")"
    [[ "$public_key" != "$admin_public_key" ]] \
        || die "The per-run AAP SSH key must differ from the persistent Cumulus administrator key"
    read -r provider_key_type provider_key_data _ <"$SSH_PUBLIC_KEY_FILE" \
        || die "Could not parse the per-run provider SSH public key"
    case "$provider_key_type" in
        ssh-ed25519|ssh-rsa|ssh-dss|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521) ;;
        *) die "Unsupported per-run provider SSH key type: ${provider_key_type:-missing}" ;;
    esac
    [[ "$provider_key_data" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] \
        || die "The per-run provider SSH public key has an invalid key payload"
    ensure_containerlab_switches
    write_cumulus_ssh_config
    SWITCH_ACCESS_CONFIGURED=true
    while IFS= read -r switch; do
        [[ -n "$switch" ]] || continue
        user="$(jq -r --arg name "$switch" \
            '.switches[] | select(.name == $name) | .ansible_user' "$SWITCH_MANIFEST_FILE")"
        switch_admin_exec "$switch" test -r /etc/sudoers.d/osac-cumulus-lab-bootstrap \
            || die "Cumulus switch $switch lacks the packaged lab sudo baseline; rebuild its Boxen image"
        switch_admin_exec "$switch" grep -Fqx \
            'cumulus ALL=(ALL) NOPASSWD: ALL' /etc/sudoers.d/osac-cumulus-lab-bootstrap \
            || die "Cumulus switch $switch has an invalid lab sudo baseline"
        switch_admin_user_exec "$switch" sudo -n true \
            || die "Cumulus switch $switch does not allow the required sudo -n provider operations"
        if switch_admin_exec "$switch" test -f /etc/sudoers.d/osac-agentless-net; then
            if switch_admin_exec "$switch" grep -Fxq '# OSAC-6752 temporary provider access' \
                /etc/sudoers.d/osac-agentless-net || switch_admin_exec "$switch" grep -Fxq \
                '# OSAC-5529 temporary provider access' /etc/sudoers.d/osac-agentless-net; then
                SWITCH_SUDOERS_CREATED_BY_RUN["$switch"]=true
            else
                die "Cumulus switch $switch already has an unrelated sudoers file at the test path"
            fi
        fi
        switch_admin_user_exec "$switch" id "$user" >/dev/null 2>&1 \
            || die "Cumulus switch $switch does not have its expected SSH user"
        if [[ "$CLEANUP_MODE" == true ]]; then
            assert_containerlab_admin_nvue_key "$switch"
        else
            ensure_containerlab_admin_nvue_key "$switch"
            reclaim_containerlab_provider_keys "$switch"
        fi
        install_containerlab_switch_provider_key "$switch" "$provider_key_type" "$provider_key_data"
        discard_containerlab_stale_candidate "$switch"
    done < <(jq -r '.switches[].name' "$SWITCH_MANIFEST_FILE")
    while IFS= read -r switch; do
        [[ -n "$switch" ]] || continue
        ssh_output="$TEMP_DIR/switch-${switch}-ssh-check.log"
        info "Provider-key SSH checkpoint: testing the per-run identity on ${switch}."
        if ! switch_provider_user_exec "$switch" sh -c \
            'sudo -n true && sudo -n bridge -j vlan show >/dev/null && sudo -n nv show bridge --output json >/dev/null' \
            >"$ssh_output" 2>&1; then
            tail -n 30 "$ssh_output" >&2
            die "Cumulus switch $switch is not reachable through the per-run provider SSH identity"
        fi
        info "Provider-key SSH checkpoint passed on ${switch}."
    done < <(jq -r '.switches[].name' "$SWITCH_MANIFEST_FILE")
    info "Containerlab Cumulus switches are reachable with the isolated provider SSH key."
}

configure_containerlab_fabric() {
    local switch pending_diff playbook_log
    while IFS= read -r switch; do
        [[ -n "$switch" ]] || continue
        # Staging the provider key can leave runner-owned pending revisions
        # behind; discard those, but never unrelated candidate changes.
        discard_containerlab_stale_candidate "$switch" provider
        if ! pending_diff="$(switch_nvue_diff provider "$switch")"; then
            die "Could not inspect pending NVUE changes on $switch"
        fi
        [[ -z "$pending_diff" ]] \
            || die "Switch $switch has pending NVUE changes; refusing to apply fabric trunk configuration"
    done < <(jq -r '.switches[].name' "$SWITCH_MANIFEST_FILE")

    playbook_log="$TEMP_DIR/fabric-setup.log"
    info "Checking declared Cumulus trunks and initializing missing ports in br_default..."
    if ! (
        cd "$AAP_DIR"
        # This is local lab bootstrap; provider-key access is checked above and
        # is still used by AAP for resource provisioning.
        uv run --locked --group development ansible-playbook \
            --inventory "$TEMP_DIR/inventory.yml" \
            --private-key "$CUMULUS_LAB_ADMIN_KEY" \
            --ssh-extra-args \
            "-o BatchMode=yes -o IdentitiesOnly=yes -o UserKnownHostsFile=$TEMP_DIR/known_hosts -o ConnectTimeout=5" \
            "$CONTAINERLAB_CONFIGURE_PLAYBOOK"
    ) >"$playbook_log" 2>&1; then
        tail -n 80 "$playbook_log" >&2
        die "Containerlab fabric trunk initialization failed"
    fi
    info "Declared Cumulus trunk ports are initialized and verified."
}

write_provider_inventory() {
    local inventory_file="$TEMP_DIR/inventory.yml"
    local host_file="$TEMP_DIR/inventory-host"
    local user_file="$TEMP_DIR/inventory-user"
    local dynamic_bmaas_ports_file=""
    local configmap_json configured_state_file expected_inventory patch_file existing_inventory
    if [[ -f "$BMAAS_HOST_PORTS_FILE" ]]; then
        dynamic_bmaas_ports_file="$BMAAS_HOST_PORTS_FILE"
    fi
    MGMT_BRIDGE="$MGMT_BRIDGE" MGMT_GW="$MGMT_GW" \
        MGMT_PREFIX="$MGMT_PREFIX" MGMT_CIDR="$MGMT_CIDR" \
        MGMT_DHCP_RANGES="$MGMT_DHCP_RANGES" \
        AGENTLESS_NET_BMAAS_HOST_PORTS_FILE="$dynamic_bmaas_ports_file" \
        "$AAP_DIR/.venv/bin/python" - "$CONTAINERLAB_INVENTORY" \
        "$CONTAINERLAB_TOPOLOGY" "$inventory_file" "$host_file" "$user_file" \
        "$SWITCH_MANIFEST_FILE" <<'PY'
import json
import ipaddress
import os
import pathlib
import re
import sys
import yaml

source_path, topology_path, output_path, host_path, user_path = map(pathlib.Path, sys.argv[1:6])
switch_manifest_path = pathlib.Path(sys.argv[6])
inventory = yaml.safe_load(source_path.read_text())
topology = yaml.safe_load(topology_path.read_text())
if not isinstance(inventory, dict):
    raise SystemExit("local lab inventory must be a mapping")
mgmt = topology.get("mgmt", {}) if isinstance(topology, dict) else {}
if not isinstance(mgmt, dict):
    raise SystemExit("Containerlab topology management network must be a mapping")
for key, env_name in (("bridge", "MGMT_BRIDGE"), ("ipv4-subnet", "MGMT_CIDR"), ("ipv4-gw", "MGMT_GW")):
    value = str(mgmt.get(key, ""))
    expected = os.environ[env_name]
    if env_name not in value and value != expected:
        raise SystemExit("Containerlab management network does not use the existing SNO libvirt network")
all_group = inventory.get("all", {})
all_vars = all_group.get("vars", {}) if isinstance(all_group, dict) else {}
if not isinstance(all_vars, dict):
    raise SystemExit("local lab all.vars must be a mapping")
children = all_group.get("children", {}) if isinstance(all_group, dict) else {}
net_nodes = children.get("net_nodes", {}) if isinstance(children, dict) else {}
hosts = net_nodes.get("hosts", {}) if isinstance(net_nodes, dict) else {}
if not isinstance(hosts, dict) or len(hosts) != 1:
    raise SystemExit("local lab inventory must define exactly one authoritative net node")
name, vars = next(iter(hosts.items()))
if not isinstance(vars, dict):
    raise SystemExit("local lab net-node inventory variables must be a mapping")
host = vars.get("ansible_host")
user = vars.get("ansible_user")
prefix = os.environ["MGMT_PREFIX"]
cidr = ipaddress.IPv4Network(os.environ["MGMT_CIDR"], strict=False)
if not isinstance(host, str) or not isinstance(user, str):
    raise SystemExit("local lab net-node inventory requires ansible_host and ansible_user")
host = host.replace("$" + "{MGMT_PREFIX}", prefix).replace("$MGMT_PREFIX", prefix)
if "$" in host or "{{" in host or "}}" in host:
    raise SystemExit("local lab net-node address contains an unresolved variable")
try:
    address = ipaddress.IPv4Address(host)
except ipaddress.AddressValueError as error:
    raise SystemExit("local lab net-node address is not an IPv4 address") from error
if address not in cidr:
    raise SystemExit("local lab net-node address is outside the SNO management network")
for item in filter(None, os.environ.get("MGMT_DHCP_RANGES", "").split(",")):
    start, end = (ipaddress.IPv4Address(part) for part in item.split("-", 1))
    if start <= address <= end:
        raise SystemExit("local lab net-node address conflicts with the SNO DHCP pool")
if user != "root":
    raise SystemExit("the Containerlab net-node must use its root SSH account")
if not re.fullmatch(r"[A-Za-z0-9_.-]+", name):
    raise SystemExit("local lab net-node inventory name contains unsupported characters")
topology_name = topology.get("name", "")
container_prefix = f"clab-{topology_name}-"
switch_group = children.get("switches", {}) if isinstance(children, dict) else {}
switch_hosts = switch_group.get("hosts", {}) if isinstance(switch_group, dict) else {}
if not isinstance(switch_hosts, dict) or not switch_hosts:
    raise SystemExit("local lab inventory must define at least one Cumulus switch")
switch_manifest = []
switch_inventory_hosts = {}
for switch_name, switch_vars in switch_hosts.items():
    if not re.fullmatch(r"[A-Za-z0-9_.-]+", switch_name) or not switch_name.startswith(container_prefix):
        raise SystemExit("local lab switch inventory name does not match the Containerlab topology")
    if not isinstance(switch_vars, dict):
        raise SystemExit("local lab switch inventory variables must be a mapping")
    switch_host = switch_vars.get("ansible_host")
    switch_user = switch_vars.get("ansible_user")
    if not isinstance(switch_host, str) or not isinstance(switch_user, str):
        raise SystemExit("local lab switch inventory requires ansible_host and ansible_user")
    switch_host = switch_host.replace("${MGMT_PREFIX}", prefix).replace("$MGMT_PREFIX", prefix)
    if "$" in switch_host or "{{" in switch_host or "}}" in switch_host:
        raise SystemExit("local lab switch address contains an unresolved variable")
    try:
        switch_address = ipaddress.IPv4Address(switch_host)
    except ipaddress.AddressValueError as error:
        raise SystemExit("local lab switch address is not an IPv4 address") from error
    if switch_address not in cidr:
        raise SystemExit("local lab switch address is outside the SNO management network")
    for item in filter(None, os.environ.get("MGMT_DHCP_RANGES", "").split(",")):
        start, end = (ipaddress.IPv4Address(part) for part in item.split("-", 1))
        if start <= switch_address <= end:
            raise SystemExit("local lab switch address conflicts with the SNO DHCP pool")
    if switch_user != "cumulus" or switch_vars.get("ansible_network_os", "cumulus") != "cumulus":
        raise SystemExit("local lab Cumulus switches must use the cumulus account and network_os")
    try:
        switch_port = int(switch_vars.get("ansible_port", 22))
    except (TypeError, ValueError) as error:
        raise SystemExit("local lab switch SSH port must be an integer") from error
    if not 1 <= switch_port <= 65535:
        raise SystemExit("local lab switch SSH port is outside the valid range")
    trunk_ports = switch_vars.get("trunk_ports")
    if not isinstance(trunk_ports, list) or not trunk_ports:
        raise SystemExit("local lab Cumulus switches require a nonempty trunk_ports list")
    if any(not isinstance(port, str) or not re.fullmatch(r"[A-Za-z0-9_.-]{1,15}", port) for port in trunk_ports):
        raise SystemExit("local lab switch trunk port contains unsupported characters")
    if len(set(trunk_ports)) != len(trunk_ports):
        raise SystemExit("local lab switch trunk_ports must be unique")
    switch_manifest.append({
        "name": switch_name,
        "ansible_host": str(switch_address),
        "ansible_user": switch_user,
        "ansible_port": switch_port,
        "trunk_ports": trunk_ports,
    })
    switch_inventory_hosts[switch_name] = {
        "ansible_host": str(switch_address),
        "ansible_user": switch_user,
        "ansible_port": switch_port,
        "ansible_network_os": "cumulus",
        "trunk_ports": trunk_ports,
    }
provisioning_network = all_vars.get("agentless_net_provisioning_network")
if not isinstance(provisioning_network, dict):
    raise SystemExit("local lab inventory must define the AgentlessNet provisioning network")
provisioning_name = provisioning_network.get("name")
provisioning_vlan = provisioning_network.get("vlan_id")
if not isinstance(provisioning_name, str) or not provisioning_name.strip():
    raise SystemExit("AgentlessNet provisioning network name must be a nonempty string")
if not isinstance(provisioning_vlan, int) or not 1 <= provisioning_vlan <= 4094:
    raise SystemExit("AgentlessNet provisioning network VLAN must be between 1 and 4094")
host_ports = all_vars.get("agentless_net_host_ports")
if not isinstance(host_ports, dict) or not host_ports:
    raise SystemExit("local lab inventory must define AgentlessNet BMI host-port mappings")
dynamic_bmaas_ports_path = os.environ.get("AGENTLESS_NET_BMAAS_HOST_PORTS_FILE", "")
if dynamic_bmaas_ports_path:
    try:
        dynamic_bmaas_ports = json.loads(pathlib.Path(dynamic_bmaas_ports_path).read_text())
    except (OSError, json.JSONDecodeError) as error:
        raise SystemExit("dynamic BMaaS host-port inventory is unreadable") from error
    if not isinstance(dynamic_bmaas_ports, dict):
        raise SystemExit("dynamic BMaaS host-port inventory must be a mapping")
    for host_name, interfaces in dynamic_bmaas_ports.items():
        if host_name in host_ports:
            raise SystemExit("dynamic BMaaS host-port inventory conflicts with a configured host")
        host_ports[host_name] = interfaces
bmaas_switch_ports = all_vars.get("agentless_net_bmaas_switch_ports", {})
if not isinstance(bmaas_switch_ports, dict):
    raise SystemExit("AgentlessNet BMaaS switch-port inventory must be a mapping")
fabric_default_ports = all_vars.get("agentless_net_fabric_default_ports", {})
if not isinstance(fabric_default_ports, dict):
    raise SystemExit("AgentlessNet fabric default-port inventory must be a mapping")
fabric_ports_claimed = set()
for switch_name, ports in fabric_default_ports.items():
    if switch_name not in switch_inventory_hosts:
        raise SystemExit("AgentlessNet fabric default-port inventory references an unknown switch")
    if not isinstance(ports, list) or not ports:
        raise SystemExit("AgentlessNet fabric default-port inventory must list at least one port per switch")
    if any(not isinstance(port, str) or not re.fullmatch(r"swp[0-9]+", port) for port in ports):
        raise SystemExit("AgentlessNet fabric default ports must be Cumulus swp ports")
    if len(set(ports)) != len(ports):
        raise SystemExit("AgentlessNet fabric default ports must be unique per switch")
    for port in ports:
        if port in switch_inventory_hosts[switch_name]["trunk_ports"]:
            raise SystemExit("AgentlessNet fabric default ports must not overlap declared Subnet trunks")
        claim = (switch_name, port)
        if claim in fabric_ports_claimed:
            raise SystemExit("AgentlessNet fabric default ports must not be assigned more than once")
        fabric_ports_claimed.add(claim)
bmaas_ports_claimed = set()
for switch_name, ports in bmaas_switch_ports.items():
    if switch_name not in switch_inventory_hosts:
        raise SystemExit("AgentlessNet BMaaS switch-port inventory references an unknown switch")
    if not isinstance(ports, list):
        raise SystemExit("AgentlessNet BMaaS switch-port inventory must be a mapping of port lists")
    for port in ports:
        if not isinstance(port, str) or not re.fullmatch(r"swp[0-9]+", port):
            raise SystemExit("AgentlessNet BMaaS switch ports must be Cumulus swp ports")
        if port in switch_inventory_hosts[switch_name]["trunk_ports"]:
            raise SystemExit("AgentlessNet BMaaS switch ports must not overlap declared Subnet trunks")
        claim = (switch_name, port)
        if claim in fabric_ports_claimed:
            raise SystemExit("AgentlessNet switch ports must not be assigned more than once")
        if claim in bmaas_ports_claimed:
            raise SystemExit("AgentlessNet BMaaS switch ports must be unique per switch")
        bmaas_ports_claimed.add(claim)
claimed_ports = set(fabric_ports_claimed)
for host_name, interfaces in host_ports.items():
    if not isinstance(host_name, str) or not re.fullmatch(r"[A-Za-z0-9_.-]{1,63}", host_name):
        raise SystemExit("AgentlessNet BMI host mapping contains an invalid host name")
    if not isinstance(interfaces, dict) or not interfaces:
        raise SystemExit("AgentlessNet BMI hosts must map at least one logical interface")
    for interface, mapping in interfaces.items():
        if not isinstance(interface, str) or not re.fullmatch(r"[A-Za-z0-9_.-]{1,15}", interface):
            raise SystemExit("AgentlessNet BMI mapping contains an invalid logical interface")
        if not isinstance(mapping, dict):
            raise SystemExit("AgentlessNet BMI interface mapping must be a mapping")
        switch = mapping.get("switch")
        port = mapping.get("port")
        if switch not in switch_inventory_hosts or not isinstance(port, str) or not re.fullmatch(r"swp[0-9]+", port):
            raise SystemExit("AgentlessNet BMI mapping must reference a known switch and Cumulus swp port")
        if port in switch_inventory_hosts[switch]["trunk_ports"]:
            raise SystemExit("AgentlessNet BMI access ports must not overlap declared Subnet trunks")
        claim = (switch, port)
        if claim in claimed_ports:
            raise SystemExit("AgentlessNet BMI switch ports must not be assigned more than once")
        claimed_ports.add(claim)
switch_manifest.sort(key=lambda item: item["name"])
output = {
    "all": {
        "vars": {
            "ansible_ssh_common_args": "-o StrictHostKeyChecking=accept-new",
            "agentless_net_provisioning_network": {
                "name": provisioning_name.strip(),
                "vlan_id": provisioning_vlan,
            },
            "agentless_net_host_ports": host_ports,
            "agentless_net_bmaas_switch_ports": bmaas_switch_ports,
            "agentless_net_fabric_default_ports": fabric_default_ports,
        },
        "children": {
            "net_nodes": {
                "hosts": {
                    name: {
                        "ansible_host": str(address),
                        "ansible_user": user,
                        "ansible_port": 2222,
                    }
                }
            },
            "switches": {"hosts": switch_inventory_hosts},
        },
    }
}
output_path.write_text(yaml.safe_dump(output, sort_keys=False))
output_path.chmod(0o600)
switch_manifest_path.write_text(json.dumps({"switches": switch_manifest}, sort_keys=True))
switch_manifest_path.chmod(0o600)
host_path.write_text(str(address) + "\n")
host_path.chmod(0o600)
user_path.write_text(user + "\n")
user_path.chmod(0o600)
PY
    AGENTLESS_NET_HOST="$(<"$host_file")"
    AGENTLESS_NET_USER="$(<"$user_file")"
    expected_inventory="$(<"$inventory_file")"
    INVENTORY_CONFIGMAP_EXPECTED="$expected_inventory"
    configmap_json="$(oc get configmap "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" -o json)" \
        || die "The existing network-fulfillment-ig ConfigMap is missing"
    configured_state_file="$(jq -r '.data.AGENTLESS_NET_STATE_FILE // "/etc/osac/agentless_network_state_agentless_lab.sqlite3"' <<<"$configmap_json")"
    [[ "$configured_state_file" == "$AGENTLESS_NET_STATE_FILE" ]] \
        || die "AGENTLESS_NET_STATE_FILE differs from the value configured in network-fulfillment-ig"
    existing_inventory="$(jq -r '.data.AGENTLESS_NET_VN_INVENTORY // ""' <<<"$configmap_json")"
    if [[ "$existing_inventory" == "$expected_inventory" ]]; then
        info "Verified the password-free AgentlessNet VN and switch inventory in network-fulfillment-ig."
        return 0
    fi
    INVENTORY_CONFIGMAP_BACKUP="$TEMP_DIR/network-fulfillment-inventory-backup.json"
    patch_file="$TEMP_DIR/network-fulfillment-inventory-patch.json"
    if ! python3 - "$configmap_json" "$expected_inventory" \
        "$INVENTORY_CONFIGMAP_BACKUP" "$patch_file" <<'PY'
import json
import os
import pathlib
import sys
import yaml

configmap_raw, expected_raw, backup_path, patch_path = sys.argv[1:]
data = json.loads(configmap_raw).get("data", {})
inventory_key = "AGENTLESS_NET_VN_INVENTORY"
original_inventory = data.get(inventory_key)
expected = yaml.safe_load(expected_raw)

if original_inventory is not None and original_inventory.rstrip("\n") != expected_raw.rstrip("\n"):
    existing = yaml.safe_load(original_inventory)
    try:
        existing_all = existing["all"]
        expected_all = expected["all"]
        old_children = existing_all["children"]
        expected_children = expected_all["children"]
        old_net_nodes = old_children["net_nodes"]
        new_net_nodes = expected_children["net_nodes"]
        runner_vars = (
            "agentless_net_provisioning_network",
            "agentless_net_host_ports",
            "agentless_net_fabric_default_ports",
        )
        expected_legacy_vars = {
            key: value
            for key, value in expected_all.get("vars", {}).items()
            if key not in runner_vars
        }
        # The runner manages the provisioning network and host ports itself, so
        # an inventory it wrote earlier may already carry them. Compare only the
        # switch inventory, which this upgrade must never change.
        existing_legacy_vars = {
            key: value
            for key, value in existing_all.get("vars", {}).items()
            if key not in runner_vars
        }
        expected_switches = json.loads(json.dumps(expected_children["switches"]))
        legacy_switches = json.loads(json.dumps(old_children.get("switches", {})))
        legacy_switches_match = "switches" not in old_children
        if not legacy_switches_match:
            # The fabric-isolation topology move removed leaf-1 swp4 from the
            # tenant trunk list; accept only that exact pre-isolation form.
            legacy_hosts = legacy_switches.get("hosts", {})
            expected_hosts = expected_switches.get("hosts", {})
            leaf_one = "clab-agentless-net-lab-leaf-1"
            normalized = json.loads(json.dumps(legacy_hosts))
            if (
                isinstance(legacy_hosts, dict)
                and isinstance(expected_hosts, dict)
                and leaf_one in normalized
                and normalized[leaf_one].get("trunk_ports") == ["swp1", "swp3", "swp4"]
                and expected_hosts.get(leaf_one, {}).get("trunk_ports") == ["swp1", "swp3"]
            ):
                normalized[leaf_one]["trunk_ports"] = ["swp1", "swp3"]
            legacy_switches_match = (
                {**legacy_switches, "hosts": normalized} == expected_switches
            )
        safe_upgrade = (
            set(existing) == {"all"}
            and existing_legacy_vars == expected_legacy_vars
            and set(old_children) in ({"net_nodes"}, {"net_nodes", "switches"})
            and old_net_nodes == new_net_nodes
            and legacy_switches_match
        )
    except (AttributeError, KeyError, TypeError):
        safe_upgrade = False
    if not safe_upgrade:
        raise SystemExit("existing AgentlessNet inventory is not the known legacy inventory")

backup = {
    "original_inventory": original_inventory,
    "expected_inventory": expected_raw,
}
patch_data = {inventory_key: expected_raw}
pathlib.Path(backup_path).write_text(json.dumps(backup))
pathlib.Path(patch_path).write_text(json.dumps({"data": patch_data}))
os.chmod(backup_path, 0o600)
os.chmod(patch_path, 0o600)
PY
    then
        die "Existing AgentlessNet inventory differs from the local lab configuration; refusing to overwrite it"
    fi
    oc patch configmap "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" \
        --type=merge --patch-file="$patch_file" >/dev/null
    INVENTORY_CONFIGMAP_CHANGED_BY_RUN=true
    configmap_json="$(oc get configmap "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" -o json)" \
        || die "Could not verify the temporary VN inventory configuration"
    jq -e --arg expected "$expected_inventory" \
        '.data.AGENTLESS_NET_VN_INVENTORY == $expected' \
        <<<"$configmap_json" >/dev/null \
        || die "network-fulfillment-ig did not retain the temporary inventory"
    info "Installed the temporary password-free VN and Cumulus switch inventory."
}

prepare_aap_ca_bundle() {
    local ingress_ca_file="${TEMP_DIR}/default-ingress-ca.pem"
    if ! oc get configmap ca-bundle -n "$OSAC_NAMESPACE" -o json \
        | jq -er '.data["bundle.pem"] | select(type == "string" and length > 0)' \
            >"$AAP_API_CA_FILE"; then
        die "Could not read the OSAC API CA bundle"
    fi
    if ! oc get configmap default-ingress-cert -n openshift-config-managed -o json \
        | jq -er '.data["ca-bundle.crt"] | select(type == "string" and length > 0)' \
            >"$ingress_ca_file"; then
        die "Could not read the OpenShift default ingress CA bundle"
    fi
    if ! python3 - "$AAP_API_CA_FILE" "$ingress_ca_file" <<'PY'
import pathlib
import sys

target, ingress = (pathlib.Path(value) for value in sys.argv[1:])
osac_bundle = target.read_text().strip()
ingress_bundle = ingress.read_text().strip()
if not osac_bundle or not ingress_bundle:
    raise SystemExit("both CA bundles must be non-empty")
target.write_text(osac_bundle + "\n" + ingress_bundle + "\n")
PY
    then
        die "Could not combine the OSAC and default ingress CA bundles"
    fi
    [[ -s "$AAP_API_CA_FILE" ]] || die "Combined OSAC and ingress CA bundle is empty"
    chmod 0600 "$AAP_API_CA_FILE"
}

sync_aap_project_revision() {
    local token route
    route="$(oc get route osac-aap -n "$OSAC_NAMESPACE" -o jsonpath='{.spec.host}')" \
        || die "Could not read the AAP Controller route"
    token="$(oc exec deployment/osac-operator -n "$OSAC_NAMESPACE" -- \
        sh -c 'printf %s "$OSAC_AAP_TOKEN"' 2>/dev/null)" \
        || die "Could not obtain the existing AAP API token from the operator environment"
    [[ -n "$route" && -n "$token" ]] || die "AAP Controller API route or token is unavailable"
    AAP_API_ROUTE="https://$route"
    AAP_API_TOKEN="$token" AAP_API_ROUTE="$AAP_API_ROUTE" \
        AAP_API_CA_FILE="$AAP_API_CA_FILE" \
        python3 - "$AAP_PROJECT_GIT_URI" "$AAP_PROJECT_GIT_BRANCH" \
        "$AAP_PROJECT_EXPECTED_REVISION" "$AAP_PROJECT_NAME" <<'PY'
import json
import os
import ssl
import sys
import time
import urllib.parse
import urllib.request

base = os.environ["AAP_API_ROUTE"].rstrip("/") + "/api/controller/v2"
token = os.environ["AAP_API_TOKEN"]
expected_url, expected_branch, expected_revision, expected_name = sys.argv[1:]
context = ssl.create_default_context(cafile=os.environ["AAP_API_CA_FILE"])

def request(url, data=None, method=None):
    headers = {"Authorization": f"Bearer {token}"}
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, context=context, timeout=20) as response:
        payload = response.read()
        return json.loads(payload) if payload else {}

def normalize(url):
    return (url or "").removesuffix(".git").rstrip("/").lower()

url = base + "/projects/?page_size=200"
projects = []
while url:
    payload = request(url)
    projects.extend(payload.get("results", []))
    url = urllib.parse.urljoin(base + "/", payload["next"]) if payload.get("next") else ""
matches = [item for item in projects if item.get("name") == expected_name]
if len(matches) != 1:
    raise SystemExit(f"AAP did not return exactly one project named {expected_name}")
project = request(base + f"/projects/{matches[0]['id']}/")
if project.get("scm_type") != "git":
    raise SystemExit("The configured AAP project does not use Git SCM")
source_changed = (
    normalize(project.get("scm_url")) != normalize(expected_url)
    or project.get("scm_branch") != expected_branch
)
if source_changed:
    request(
        base + f"/projects/{project['id']}/",
        data=json.dumps({"scm_url": expected_url, "scm_branch": expected_branch}).encode(),
        method="PATCH",
    )
    project = request(base + f"/projects/{project['id']}/")
    if normalize(project.get("scm_url")) != normalize(expected_url) or project.get("scm_branch") != expected_branch:
        raise SystemExit("AAP did not retain the requested project source and branch")
if source_changed or project.get("scm_revision") != expected_revision:
    update = request(
        base + f"/projects/{project['id']}/update/",
        data=b"{}",
        method="POST",
    )
    update_id = update.get("id")
    for _ in range(120):
        time.sleep(5)
        if update_id is not None:
            update_state = request(base + f"/project_updates/{update_id}/").get("status")
            if update_state in ("failed", "error", "canceled"):
                raise SystemExit(f"AAP project synchronization ended in {update_state}")
        project = request(base + f"/projects/{project['id']}/")
        if project.get("scm_revision") == expected_revision:
            break
        if project.get("status") in ("failed", "error"):
            raise SystemExit(f"AAP project synchronization ended in {project['status']}")
    else:
        raise SystemExit("AAP project did not synchronize to the requested source revision")
if project.get("scm_revision") != expected_revision:
    raise SystemExit("AAP project SCM revision does not match the requested source revision")
print(f"AAP project {expected_name} synchronized to the requested source revision.")
PY
    unset token
}

configure_aap_execution_environment() {
    local token route
    route="$(oc get route osac-aap -n "$OSAC_NAMESPACE" -o jsonpath='{.spec.host}')" \
        || die "Could not read the AAP Controller route"
    token="$(oc exec deployment/osac-operator -n "$OSAC_NAMESPACE" -- \
        sh -c 'printf %s "$OSAC_AAP_TOKEN"' 2>/dev/null)" \
        || die "Could not obtain the existing AAP API token from the operator environment"
    [[ -n "$route" && -n "$token" ]] || die "AAP Controller API route or token is unavailable"
    AAP_API_ROUTE="https://$route"
    AAP_API_TOKEN="$token" AAP_API_ROUTE="$AAP_API_ROUTE" \
        AAP_API_CA_FILE="$AAP_API_CA_FILE" \
        AAP_EXECUTION_ENVIRONMENT_NAME="$AAP_EXECUTION_ENVIRONMENT_NAME" \
        AAP_IMAGE="$AAP_IMAGE" python3 - <<'PY'
import json
import os
import ssl
import urllib.parse
import urllib.request

base = os.environ["AAP_API_ROUTE"].rstrip("/") + "/api/controller/v2"
token = os.environ["AAP_API_TOKEN"]
expected_name = os.environ["AAP_EXECUTION_ENVIRONMENT_NAME"]
expected_image = os.environ["AAP_IMAGE"]
expected_pull = "always"
context = ssl.create_default_context(cafile=os.environ["AAP_API_CA_FILE"])

def request(url, data=None, method=None):
    headers = {"Authorization": f"Bearer {token}"}
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, context=context, timeout=20) as response:
        payload = response.read()
        return json.loads(payload) if payload else {}

url = base + "/execution_environments/?page_size=200"
items = []
while url:
    payload = request(url)
    items.extend(payload.get("results", []))
    url = urllib.parse.urljoin(base + "/", payload["next"]) if payload.get("next") else ""
matches = [item for item in items if item.get("name") == expected_name]
if len(matches) != 1:
    raise SystemExit(f"AAP did not return exactly one execution environment named {expected_name}")

endpoint = base + f"/execution_environments/{matches[0]['id']}/"
environment = request(endpoint)
if environment.get("image") == expected_image and environment.get("pull") == expected_pull:
    print(f"AAP execution environment {expected_name} already uses the requested image.")
else:
    request(
        endpoint,
        data=json.dumps({"image": expected_image, "pull": expected_pull}).encode(),
        method="PATCH",
    )
    environment = request(endpoint)
    if environment.get("image") != expected_image or environment.get("pull") != expected_pull:
        raise SystemExit(f"AAP did not retain the requested image for {expected_name}")
    print(f"Updated AAP execution environment {expected_name} to the requested image.")
PY
    unset token
}

prepare_aap_networking_instance_group() {
    info "Using the existing network worker Pod configuration and network-fulfillment-ig envFrom for the net-node and switches."
}

wait_for_existing_provider_deletions() {
    local deadline=$((SECONDS + 600)) current pending last_pending=""
    while ((SECONDS < deadline)); do
        if ! current="$(oc get externalippools,subnets,virtualnetworks \
            -n "$NETWORKING_NAMESPACE" -o json)"; then
            PREEXISTING_PROVIDER_CLEANUP_PENDING=true
            printf 'ERROR: could not inspect existing AgentlessNet provider deletions\n' >&2
            return 1
        fi
        if ! pending="$(jq -ce '[.items[]? | select(.metadata.deletionTimestamp != null)
            | {kind:.kind,name:.metadata.name,finalizers:(.metadata.finalizers // [])}]
            | sort_by(.kind,.name)' <<<"$current")"; then
            PREEXISTING_PROVIDER_CLEANUP_PENDING=true
            printf 'ERROR: could not parse existing AgentlessNet provider deletions\n' >&2
            return 1
        fi
        if [[ "$pending" == '[]' ]]; then
            PREEXISTING_PROVIDER_CLEANUP_PENDING=false
            return 0
        fi
        PREEXISTING_PROVIDER_CLEANUP_PENDING=true
        if [[ "$pending" != "$last_pending" ]]; then
            info "Waiting for existing AgentlessNet provider cleanup: ${pending}"
            last_pending="$pending"
        fi
        sleep 5
    done
    printf 'ERROR: existing AgentlessNet provider resources remain in deletion: %s\n' \
        "$pending" >&2
    return 1
}

restore_provider_inventory_config() {
    local current_json patch_file
    [[ "$INVENTORY_CONFIGMAP_CHANGED_BY_RUN" == true ]] || return 0
    [[ -f "$INVENTORY_CONFIGMAP_BACKUP" ]] || {
        printf 'ERROR: the temporary AgentlessNet ConfigMap backup is missing\n' >&2
        return 1
    }
    current_json="$(oc get configmap "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" -o json)" \
        || { printf 'ERROR: cannot read network-fulfillment-ig during inventory cleanup\n' >&2; return 1; }
    jq -e --arg expected "$INVENTORY_CONFIGMAP_EXPECTED" \
        '.data.AGENTLESS_NET_VN_INVENTORY == $expected' \
        <<<"$current_json" >/dev/null \
        || { printf 'ERROR: network-fulfillment-ig inventory changed during the test; preserving its current value\n' >&2; return 1; }
    patch_file="$TEMP_DIR/network-fulfillment-inventory-remove.json"
    python3 - "$INVENTORY_CONFIGMAP_BACKUP" "$patch_file" <<'PY'
import json
import os
import pathlib
import sys

backup_path, patch_path = map(pathlib.Path, sys.argv[1:])
backup = json.loads(backup_path.read_text())
restore_data = {
    "AGENTLESS_NET_VN_INVENTORY": backup["original_inventory"],
}
patch_path.write_text(json.dumps({"data": restore_data}))
os.chmod(patch_path, 0o600)
PY
    oc patch configmap "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" \
        --type=merge --patch-file="$patch_file" >/dev/null
    current_json="$(oc get configmap "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" -o json)" \
        || { printf 'ERROR: cannot verify VN inventory cleanup\n' >&2; return 1; }
    jq -e --slurpfile backup "$INVENTORY_CONFIGMAP_BACKUP" '
      (.data | has("AGENTLESS_NET_VN_INVENTORY")) == ($backup[0].original_inventory != null)
      and .data.AGENTLESS_NET_VN_INVENTORY == $backup[0].original_inventory
    ' <<<"$current_json" >/dev/null \
        || { printf 'ERROR: original AgentlessNet inventory was not restored\n' >&2; return 1; }
    INVENTORY_CONFIGMAP_CHANGED_BY_RUN=false
}

configure_nat_gateway_uplink() {
    local current_json current_owner backup_json resource_version
    local original_present original_value annotations_present patch_file
    local current_present current_value
    [[ "$SUITE_USES_NAT_GATEWAY" == true ]] || return 0
    current_json="$(oc get configmap "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" -o json)" \
        || die "Could not read network-fulfillment-ig before configuring the NATGateway test uplink"
    current_owner="$(jq -r --arg key "$NAT_GATEWAY_UPLINK_OWNER_ANNOTATION" \
        '.metadata.annotations[$key] // ""' <<<"$current_json")"
    if [[ -n "$current_owner" ]]; then
        if [[ "$CLEANUP_MODE" != true ]]; then
            die "A previous NATGateway test still owns the network uplink override; run --cleanup --nat-gateway first"
        fi
        backup_json="$(jq -r --arg key "$NAT_GATEWAY_UPLINK_BACKUP_ANNOTATION" \
            '.metadata.annotations[$key] // ""' <<<"$current_json")"
        jq -e --arg owner "$current_owner" \
            '.owner == $owner and (.original_present | type == "boolean")
             and (.original_value | type == "string")
             and (.original_annotations_present | type == "boolean")' <<<"$backup_json" >/dev/null \
            || die "Saved NATGateway uplink recovery metadata is invalid"
        current_present="$(jq -r '.data | has("AGENTLESS_NET_EXTERNAL_INTERFACE")' <<<"$current_json")"
        current_value="$(jq -r '.data.AGENTLESS_NET_EXTERNAL_INTERFACE // ""' <<<"$current_json")"
        if [[ "$current_present" != true || "$current_value" != eth2 ]]; then
            jq -e --argjson present "$current_present" --arg value "$current_value" \
                --slurpfile backup <(printf '%s\n' "$backup_json") '
              ($backup[0].original_present == $present)
              and (if $present then $backup[0].original_value == $value else true end)' \
                <<<"$current_json" >/dev/null \
                || die "The NATGateway uplink changed after the interrupted run; preserving the current ConfigMap"
            resource_version="$(jq -er '.metadata.resourceVersion' <<<"$current_json")" \
                || die "network-fulfillment-ig has no resourceVersion for guarded NATGateway cleanup recovery"
            patch_file="${TEMP_DIR}/nat-gateway-uplink-recovery-patch.json"
            jq -n --arg rv "$resource_version" \
                --arg owner_key "$NAT_GATEWAY_UPLINK_OWNER_ANNOTATION" \
                --arg backup_key "$NAT_GATEWAY_UPLINK_BACKUP_ANNOTATION" \
                --arg owner "$current_owner" --arg backup "$backup_json" \
                --argjson present "$current_present" --arg value "$current_value" '
              [{op:"test",path:"/metadata/resourceVersion",value:$rv},
               {op:"test",path:("/metadata/annotations/" + ($owner_key | gsub("/";"~1"))),value:$owner},
               {op:"test",path:("/metadata/annotations/" + ($backup_key | gsub("/";"~1"))),value:$backup}]
              + (if $present then
                   [{op:"test",path:"/data/AGENTLESS_NET_EXTERNAL_INTERFACE",value:$value}]
                 else [] end)
              + [{op:"add",path:"/data/AGENTLESS_NET_EXTERNAL_INTERFACE",value:"eth2"}]' \
                >"$patch_file" \
                || die "Could not prepare guarded NATGateway uplink recovery"
            oc patch configmap "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" \
                --type=json --patch-file="$patch_file" >/dev/null \
                || die "Could not reapply the guarded NATGateway uplink override for cleanup"
            current_json="$(oc get configmap "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" -o json)" \
                || die "Could not verify the recovered NATGateway uplink override"
            jq -e --arg owner_key "$NAT_GATEWAY_UPLINK_OWNER_ANNOTATION" \
                --arg backup_key "$NAT_GATEWAY_UPLINK_BACKUP_ANNOTATION" \
                --arg owner "$current_owner" --arg backup "$backup_json" '
              .data.AGENTLESS_NET_EXTERNAL_INTERFACE == "eth2"
              and .metadata.annotations[$owner_key] == $owner
              and .metadata.annotations[$backup_key] == $backup' <<<"$current_json" >/dev/null \
                || die "network-fulfillment-ig did not retain the guarded NATGateway uplink recovery"
            info "Reapplied the NATGateway uplink override after the deployment restored its original value."
        fi
        NAT_GATEWAY_UPLINK_OWNER="$current_owner"
        NAT_GATEWAY_UPLINK_BACKUP="$backup_json"
        NAT_GATEWAY_UPLINK_EXPECTED=eth2
        NAT_GATEWAY_UPLINK_CHANGED_BY_RUN=true
        return 0
    fi
    [[ "$CLEANUP_MODE" != true ]] || return 0

    original_present="$(jq -r '.data | has("AGENTLESS_NET_EXTERNAL_INTERFACE")' <<<"$current_json")"
    original_value="$(jq -r '.data.AGENTLESS_NET_EXTERNAL_INTERFACE // ""' <<<"$current_json")"
    annotations_present="$(jq -r '(.metadata.annotations | type) == "object"' <<<"$current_json")"
    NAT_GATEWAY_UPLINK_OWNER="vlan-e2e-natgw-${DHCP_CLIENT_PREFIX}"
    NAT_GATEWAY_UPLINK_EXPECTED=eth2
    backup_json="$(jq -cn --arg owner "$NAT_GATEWAY_UPLINK_OWNER" \
        --argjson present "$original_present" --arg value "$original_value" \
        --argjson annotations_present "$annotations_present" \
        '{owner:$owner,original_present:$present,original_value:$value,
          original_annotations_present:$annotations_present}')"
    resource_version="$(jq -er '.metadata.resourceVersion' <<<"$current_json")" \
        || die "network-fulfillment-ig has no resourceVersion for a guarded NATGateway uplink update"
    patch_file="${TEMP_DIR}/nat-gateway-uplink-patch.json"
    jq -n --arg rv "$resource_version" --arg owner_key "$NAT_GATEWAY_UPLINK_OWNER_ANNOTATION" \
        --arg backup_key "$NAT_GATEWAY_UPLINK_BACKUP_ANNOTATION" \
        --arg owner "$NAT_GATEWAY_UPLINK_OWNER" --arg backup "$backup_json" \
        --arg annotations_present "$annotations_present" '
      [{op:"test",path:"/metadata/resourceVersion",value:$rv}]
      + (if $annotations_present == "true" then [] else
          [{op:"add",path:"/metadata/annotations",value:{}}] end)
      + [
          {op:"add",path:("/metadata/annotations/" + ($owner_key | gsub("/";"~1"))),value:$owner},
          {op:"add",path:("/metadata/annotations/" + ($backup_key | gsub("/";"~1"))),value:$backup},
          {op:"add",path:"/data/AGENTLESS_NET_EXTERNAL_INTERFACE",value:"eth2"}
        ]' >"$patch_file" || die "Could not prepare the guarded NATGateway uplink patch"
    oc patch configmap "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" \
        --type=json --patch-file="$patch_file" >/dev/null \
        || die "Could not install the temporary NATGateway uplink override"
    current_json="$(oc get configmap "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" -o json)" \
        || die "Could not verify the NATGateway uplink override"
    jq -e --arg owner_key "$NAT_GATEWAY_UPLINK_OWNER_ANNOTATION" \
        --arg backup_key "$NAT_GATEWAY_UPLINK_BACKUP_ANNOTATION" \
        --arg owner "$NAT_GATEWAY_UPLINK_OWNER" --arg backup "$backup_json" '
      .data.AGENTLESS_NET_EXTERNAL_INTERFACE == "eth2"
      and .metadata.annotations[$owner_key] == $owner
      and .metadata.annotations[$backup_key] == $backup' <<<"$current_json" >/dev/null \
        || die "network-fulfillment-ig did not retain the guarded NATGateway uplink override"
    NAT_GATEWAY_UPLINK_BACKUP="$backup_json"
    NAT_GATEWAY_UPLINK_CHANGED_BY_RUN=true
    info "Configured the AAP network instance group to use external interface eth2 for NATGateway jobs."
}

restore_nat_gateway_uplink() {
    local current_json resource_version backup_json patch_file owner annotations_empty_after_restore
    [[ "$NAT_GATEWAY_UPLINK_CHANGED_BY_RUN" == true ]] || return 0
    current_json="$(oc get configmap "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" -o json)" \
        || { printf 'ERROR: cannot read network-fulfillment-ig while restoring the NATGateway uplink\n' >&2; return 1; }
    owner="$(jq -r --arg key "$NAT_GATEWAY_UPLINK_OWNER_ANNOTATION" \
        '.metadata.annotations[$key] // ""' <<<"$current_json")"
    jq -e --arg owner "$NAT_GATEWAY_UPLINK_OWNER" \
        --arg owner_key "$NAT_GATEWAY_UPLINK_OWNER_ANNOTATION" \
        --arg backup_key "$NAT_GATEWAY_UPLINK_BACKUP_ANNOTATION" \
        --arg backup "$NAT_GATEWAY_UPLINK_BACKUP" '
      .metadata.annotations[$owner_key] == $owner
      and .metadata.annotations[$backup_key] == $backup
      and .data.AGENTLESS_NET_EXTERNAL_INTERFACE == "eth2"' \
        <<<"$current_json" >/dev/null \
        || { printf 'ERROR: NATGateway uplink override changed; preserving its current ConfigMap value\n' >&2; return 1; }
    jq -e --arg owner "$owner" \
        '.owner == $owner and (.original_present | type == "boolean")
         and (.original_value | type == "string")
         and (.original_annotations_present | type == "boolean")' <<<"$NAT_GATEWAY_UPLINK_BACKUP" >/dev/null \
        || { printf 'ERROR: saved NATGateway uplink recovery metadata is invalid\n' >&2; return 1; }
    annotations_empty_after_restore="$(jq -r --arg owner_key "$NAT_GATEWAY_UPLINK_OWNER_ANNOTATION" \
        --arg backup_key "$NAT_GATEWAY_UPLINK_BACKUP_ANNOTATION" \
        '((.metadata.annotations // {}) | del(.[$owner_key], .[$backup_key]) | length) == 0' \
        <<<"$current_json")"
    resource_version="$(jq -er '.metadata.resourceVersion' <<<"$current_json")" || return 1
    patch_file="${TEMP_DIR}/nat-gateway-uplink-restore.json"
    jq -n --arg rv "$resource_version" --arg owner "$owner" \
        --arg owner_key "$NAT_GATEWAY_UPLINK_OWNER_ANNOTATION" \
        --arg backup_key "$NAT_GATEWAY_UPLINK_BACKUP_ANNOTATION" \
        --argjson remove_empty_annotations "$annotations_empty_after_restore" \
        --slurpfile backup <(printf '%s\n' "$NAT_GATEWAY_UPLINK_BACKUP") '
      [{op:"test",path:"/metadata/resourceVersion",value:$rv},
       {op:"test",path:("/metadata/annotations/" + ($owner_key | gsub("/";"~1"))),value:$owner},
       {op:"test",path:"/data/AGENTLESS_NET_EXTERNAL_INTERFACE",value:"eth2"}]
      + (if $backup[0].original_present then
          [{op:"replace",path:"/data/AGENTLESS_NET_EXTERNAL_INTERFACE",value:$backup[0].original_value}]
        else [{op:"remove",path:"/data/AGENTLESS_NET_EXTERNAL_INTERFACE"}] end)
      + [{op:"remove",path:("/metadata/annotations/" + ($owner_key | gsub("/";"~1")))},
         {op:"remove",path:("/metadata/annotations/" + ($backup_key | gsub("/";"~1")))}]
      + (if ($backup[0].original_annotations_present | not)
          and $remove_empty_annotations
          then [{op:"remove",path:"/metadata/annotations"}] else [] end)' \
        >"$patch_file" || return 1
    oc patch configmap "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" \
        --type=json --patch-file="$patch_file" >/dev/null || return 1
    current_json="$(oc get configmap "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" -o json)" \
        || return 1
    jq -e --slurpfile backup <(printf '%s\n' "$NAT_GATEWAY_UPLINK_BACKUP") '
      ((.data | has("AGENTLESS_NET_EXTERNAL_INTERFACE")) == $backup[0].original_present)
      and (if $backup[0].original_present then
        .data.AGENTLESS_NET_EXTERNAL_INTERFACE == $backup[0].original_value
      else (.data | has("AGENTLESS_NET_EXTERNAL_INTERFACE") | not) end)
      and ((.metadata.annotations // {}) | has("osac.openshift.io/vlan-e2e-natgw-uplink-owner") | not)
      and ((.metadata.annotations // {}) | has("osac.openshift.io/vlan-e2e-natgw-uplink-original") | not)' \
        <<<"$current_json" >/dev/null || return 1
    NAT_GATEWAY_UPLINK_CHANGED_BY_RUN=false
    NAT_GATEWAY_UPLINK_OWNER=""
    NAT_GATEWAY_UPLINK_BACKUP=""
    info "Restored the original AgentlessNet AAP external-interface setting."
}

remove_netnode_public_key() {
    local public_key
    [[ "$SSH_PUBLIC_KEY_INSTALLED_BY_RUN" == true && -f "$SSH_PUBLIC_KEY_FILE" ]] || return 0
    public_key="$(<"$SSH_PUBLIC_KEY_FILE")"
    docker exec "$CONTAINERLAB_NET_NODE" sh -c '
        set -eu
        public_key=$1
        keep_empty=$2
        authorized=/root/.ssh/authorized_keys
        [ -f "$authorized" ] || exit 0
        temporary=/root/.ssh/authorized_keys.osac-5529
        awk -v key="$public_key" "\$0 != key" "$authorized" >"$temporary"
        if [ -s "$temporary" ] || [ "$keep_empty" = true ]; then
            chmod 0600 "$temporary"
            mv "$temporary" "$authorized"
        else
            rm -f "$temporary" "$authorized"
        fi
    ' sh "$public_key" "$SSH_AUTHORIZED_KEYS_EXISTED"
    SSH_PUBLIC_KEY_INSTALLED_BY_RUN=false
}

restore_containerlab_netnode_access() {
    [[ "$CONTAINERLAB_ACCESS_CONFIGURED" == true ]] || return 0
    if [[ "$NETNODE_SSHD_CREATED_BY_RUN" == true || "$NETNODE_SUDOERS_CREATED_BY_RUN" == true ]]; then
        docker exec "$CONTAINERLAB_NET_NODE" sh -c '
            set -eu
            if [ "$1" = true ] && [ -s /run/sshd-osac-5529.pid ]; then
                kill "$(cat /run/sshd-osac-5529.pid)" >/dev/null 2>&1 || true
                rm -f /run/sshd-osac-5529.pid
            fi
            if [ "$2" = true ] && grep -Fxq "# OSAC-5529 temporary provider access" /etc/sudoers.d/osac-agentless-net; then
                rm -f /etc/sudoers.d/osac-agentless-net
            fi
        ' sh "$NETNODE_SSHD_CREATED_BY_RUN" "$NETNODE_SUDOERS_CREATED_BY_RUN"
    fi
    NETNODE_SSHD_CREATED_BY_RUN=false
    NETNODE_SUDOERS_CREATED_BY_RUN=false
    CONTAINERLAB_ACCESS_CONFIGURED=false
}

remove_containerlab_switch_keys() {
    local switch pending_diff key_config active_key
    [[ "$SWITCH_ACCESS_CONFIGURED" == true ]] || return 0
    while IFS= read -r switch; do
        [[ -n "$switch" ]] || continue
        [[ "${SWITCH_NVUE_KEY_INSTALLED_BY_RUN[$switch]:-false}" == true ]] || continue
        pending_diff="$(switch_nvue_diff admin "$switch")" || {
            printf 'ERROR: could not inspect NVUE changes before provider-key cleanup on %s\n' "$switch" >&2
            return 1
        }
        if [[ -n "$pending_diff" ]] && grep -Fv -- "$PROVIDER_NVUE_KEY_ID" <<<"$pending_diff" | grep -q .; then
            printf 'ERROR: unrelated NVUE candidate changes exist on %s; preserving them and the provider key\n' "$switch" >&2
            return 1
        fi
        key_config="$(switch_admin_user_exec "$switch" nv show system aaa user cumulus ssh authorized-key --output json)" || {
            printf 'ERROR: could not inspect NVUE authorized keys before provider-key cleanup on %s\n' "$switch" >&2
            return 1
        }
        active_key=false
        if jq -e --arg id "$PROVIDER_NVUE_KEY_ID" 'has($id)' <<<"$key_config" >/dev/null; then
            active_key=true
        fi
        if [[ "$active_key" == true ]] || grep -Fq -- "$PROVIDER_NVUE_KEY_ID" <<<"$pending_diff"; then
            switch_admin_user_exec "$switch" nv unset system aaa user cumulus ssh authorized-key \
                "$PROVIDER_NVUE_KEY_ID" || {
                printf 'ERROR: could not stage removal of the per-run NVUE key on %s\n' "$switch" >&2
                return 1
            }
            pending_diff="$(switch_nvue_diff admin "$switch")" || {
                printf 'ERROR: could not inspect NVUE provider-key removal on %s\n' "$switch" >&2
                return 1
            }
            if [[ -n "$pending_diff" ]] && grep -Fv -- "$PROVIDER_NVUE_KEY_ID" <<<"$pending_diff" | grep -q .; then
                printf 'ERROR: unrelated NVUE candidate changes appeared on %s; preserving them\n' "$switch" >&2
                return 1
            fi
            if [[ -n "$pending_diff" ]]; then
                switch_admin_user_exec "$switch" nv config apply --assume-yes || {
                    printf 'ERROR: could not apply provider-key removal on %s\n' "$switch" >&2
                    return 1
                }
            fi
        fi
        key_config="$(switch_admin_user_exec "$switch" nv show system aaa user cumulus ssh authorized-key --output json)" || {
            printf 'ERROR: could not verify NVUE provider-key cleanup on %s\n' "$switch" >&2
            return 1
        }
        if jq -e --arg id "$PROVIDER_NVUE_KEY_ID" 'has($id)' <<<"$key_config" >/dev/null; then
            printf 'ERROR: per-run NVUE provider key remains configured on %s\n' "$switch" >&2
            return 1
        fi
        pending_diff="$(switch_nvue_diff admin "$switch")" || return 1
        [[ -z "$pending_diff" ]] || {
            printf 'ERROR: NVUE candidate changes remain after provider-key cleanup on %s\n' "$switch" >&2
            return 1
        }
        SWITCH_NVUE_KEY_INSTALLED_BY_RUN["$switch"]=false
    done < <(jq -r '.switches[].name' "$SWITCH_MANIFEST_FILE")
}

restore_containerlab_switch_access() {
    local switch
    [[ "$SWITCH_ACCESS_CONFIGURED" == true ]] || return 0
    while IFS= read -r switch; do
        [[ -n "$switch" ]] || continue
        if [[ "${SWITCH_SUDOERS_CREATED_BY_RUN[$switch]:-false}" == true ]]; then
            switch_admin_exec "$switch" sh -c '
                if grep -Fxq "# OSAC-6752 temporary provider access" /etc/sudoers.d/osac-agentless-net \
                    || grep -Fxq "# OSAC-5529 temporary provider access" /etc/sudoers.d/osac-agentless-net; then
                    rm -f /etc/sudoers.d/osac-agentless-net
                fi
            ' || return 1
            SWITCH_SUDOERS_CREATED_BY_RUN["$switch"]=false
        fi
    done < <(jq -r '.switches[].name' "$SWITCH_MANIFEST_FILE")
    SWITCH_ACCESS_CONFIGURED=false
}

restore_dhcp_supervisor() {
    local baseline_subnets
    [[ "$SUPERVISOR_CONFIG_CREATED_BY_RUN" == true ]] || return 0
    [[ -s "$BASELINE_STATE_FILE" ]] || return 0
    baseline_subnets="$(jq -r '.subnets | length' "$BASELINE_STATE_FILE")"
    [[ "$baseline_subnets" == 0 ]] || return 0

    if docker exec "$CONTAINERLAB_NET_NODE" supervisorctl \
        -c /etc/agentless-net/supervisord.conf pid >/dev/null 2>&1; then
        [[ "$SUPERVISOR_DAEMON_STARTED_BY_RUN" == true ]] || return 0
        docker exec "$CONTAINERLAB_NET_NODE" supervisorctl \
            -c /etc/agentless-net/supervisord.conf shutdown >/dev/null 2>&1 || true
        for ((attempt = 1; attempt <= 15; attempt++)); do
            if ! docker exec "$CONTAINERLAB_NET_NODE" supervisorctl \
                -c /etc/agentless-net/supervisord.conf pid >/dev/null 2>&1; then
                break
            fi
            sleep 1
        done
        docker exec "$CONTAINERLAB_NET_NODE" supervisorctl \
            -c /etc/agentless-net/supervisord.conf pid >/dev/null 2>&1 \
            && return 1
    fi
    docker exec "$CONTAINERLAB_NET_NODE" sh -c '
        if grep -Fxq "# OSAC-6752 temporary DHCP supervisor configuration" /etc/agentless-net/supervisord.conf; then
            rm -f /etc/agentless-net/supervisord.conf
        fi
    ' || return 1
    SUPERVISOR_CONFIG_CREATED_BY_RUN=false
    SUPERVISOR_DAEMON_STARTED_BY_RUN=false
}

restore_aap_ssh_key() {
    local patch_file="$TEMP_DIR/aap-networking-key-remove.json" current
    [[ "$SSH_KEY_CREATED_BY_RUN" == true ]] || return 0
    current="$(oc get secret "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" -o json)" \
        || { printf 'ERROR: cannot verify the temporary AAP SSH key before cleanup\n' >&2; return 1; }
    if [[ "$(jq -r --arg key "$AAP_SSH_KEY_SECRET_KEY" '.data[$key] // ""' <<<"$current")" == "" ]] \
        && [[ "$(jq -r --arg key "$AAP_SSH_KEY_SECRET_ANNOTATION" \
          '.metadata.annotations[$key] // ""' <<<"$current")" == "$SSH_KEY_ORIGINAL_ANNOTATION" ]]; then
        SSH_KEY_CREATED_BY_RUN=false
        SSH_KEY_EXPECTED_BASE64=""
        SSH_KEY_ORIGINAL_ANNOTATION=""
        return 0
    fi
    if [[ "$(jq -r --arg key "$AAP_SSH_KEY_SECRET_KEY" '.data[$key] // ""' <<<"$current")" \
        != "$SSH_KEY_EXPECTED_BASE64" ]] \
        || [[ "$(jq -r --arg key "$AAP_SSH_KEY_SECRET_ANNOTATION" \
          '.metadata.annotations[$key] // ""' <<<"$current")" != OSAC-5529 ]]; then
        printf 'ERROR: the temporary AAP SSH key changed during the run; preserving the current Secret value\n' >&2
        return 1
    fi
    python3 - "$AAP_SSH_KEY_SECRET_KEY" "$AAP_SSH_KEY_SECRET_ANNOTATION" \
        "$SSH_KEY_ORIGINAL_ANNOTATION" "$patch_file" <<'PY'
import json
import pathlib
import sys

data_key, annotation_key, original_annotation, patch_path = sys.argv[1:]
payload = {"data": {data_key: None}}
if not original_annotation:
    payload["metadata"] = {"annotations": {annotation_key: None}}
pathlib.Path(patch_path).write_text(json.dumps(payload))
PY
    oc patch secret "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" \
        --type=merge --patch-file="$patch_file" >/dev/null
    current="$(oc get secret "$AAP_NETWORKING_SECRET" -n "$OSAC_NAMESPACE" -o json)" \
        || { printf 'ERROR: cannot verify AAP SSH-key cleanup\n' >&2; return 1; }
    jq -e --arg data_key "$AAP_SSH_KEY_SECRET_KEY" \
        --arg annotation_key "$AAP_SSH_KEY_SECRET_ANNOTATION" \
        --arg annotation "$SSH_KEY_ORIGINAL_ANNOTATION" \
        '(.data | has($data_key) | not) and ((.metadata.annotations[$annotation_key] // "") == $annotation)' \
        <<<"$current" >/dev/null || { printf 'ERROR: AAP networking Secret did not return to its original SSH-key state\n' >&2; return 1; }
    SSH_KEY_CREATED_BY_RUN=false
    SSH_KEY_EXPECTED_BASE64=""
    SSH_KEY_ORIGINAL_ANNOTATION=""
}

deployment_settings() {
    helm get values osac -n "$OSAC_NAMESPACE" --all -o json | jq -ce '{
      aap: {
        bootstrapImage: .aap.bootstrap.image,
        eeImage: .aap.configAsCode.eeImage,
        projectGitUri: .aap.configAsCode.projectGitUri,
        projectGitBranch: .aap.configAsCode.projectGitBranch,
        publishTemplatesEnabled: .aap.instanceGroups.publishTemplates.enabled,
        stateFile: .aap.instanceGroups.networkFulfillment.config.AGENTLESS_NET_STATE_FILE
      },
      operator: {
        image: {
          repository: .operator.image.repository,
          tag: .operator.image.tag
        }
      },
      fulfillment: {
        image: {
          repository: .service.images.service.repository,
          tag: .service.images.service.tag
        }
      },
      bmf: {
        image: {
          repository: .bmf.image.repository,
          tag: .bmf.image.tag
        },
        replicaCount: .bmf.replicaCount,
        metal3Enabled: .bmf.metal3.enabled,
        metal3Namespace: .bmf.metal3.namespace
      },
      service: {
        eventPublisherEnabled: (.service.eventPublisher.enabled // false),
        caasEnabled: .global.services.caas.enabled,
        vmaasEnabled: .global.services.vmaas.enabled,
        bmaasEnabled: .global.services.bmaas.enabled
      },
      networking: {
        fabricManager: .global.networking.fabricManager,
        k8sManager: .global.networking.k8sManager,
        provisioningEnabled: (.global.networking.provisioningEnabled // false),
        addressPlan: .global.networking.networkClass.addressPlan
      }
    }'
}

prepare_upgrade_values() {
    local previous_json="$TEMP_DIR/previous-helm-values.json"
    local previous_yaml="$TEMP_DIR/previous-helm-values.yaml"
    helm get values osac -n "$OSAC_NAMESPACE" --all -o json >"$previous_json" \
        || die "Could not capture the existing Helm values for a schema-compatible upgrade"
    python3 - "$previous_json" "$previous_yaml" \
        "${INSTALLER_DIR}/values/${OSAC_PROFILE}/instance.yaml" <<'PY'
import json
import os
import pathlib
import sys
import yaml

source_path, output_path, profile_path = sys.argv[1:]
with open(source_path, encoding="utf-8") as stream:
    values = json.load(stream)
if not isinstance(values, dict):
    raise SystemExit("Existing Helm values must be a mapping")
with open(profile_path, encoding="utf-8") as stream:
    profile_values = yaml.safe_load(stream) or {}

# This development release predates removal of the CSI subcharts and VAST
# storage-operations credential values from the current umbrella chart.
values.pop("csiBackends", None)
values.pop("csiDriver", None)

# The long-lived lab release can contain fields removed from this checkout's
# chart schema. Drop only those known legacy fields before validating upgrades.
legacy_network_class = values.pop("networkClass", None)
global_values = values.get("global")
if isinstance(global_values, dict):
    global_values.pop("expertOverrides", None)
    networking = global_values.get("networking")
    if isinstance(networking, dict):
        networking.pop("netris", None)
        network_class = networking.get("networkClass")
        if not isinstance(network_class, dict):
            network_class = {}
            networking["networkClass"] = network_class
        network_class.pop("title", None)
        network_class.pop("description", None)
        if isinstance(legacy_network_class, dict):
            legacy_defaults = legacy_network_class.get("defaults")
            if isinstance(legacy_defaults, dict):
                network_class.setdefault("defaults", legacy_defaults)
        defaults = network_class.get("defaults")
        if isinstance(defaults, dict):
            defaults.pop("enableNatGateway", None)
    profile_global = profile_values.get("global")
    profile_services = profile_global.get("services") if isinstance(profile_global, dict) else None
    if isinstance(profile_services, dict):
        global_values["services"] = profile_services

# These fields have moved into the shared Global Networking contract and the
# fulfillment service now owns whether manager provisioning is enabled.
operator = values.get("operator")
if isinstance(operator, dict):
    controllers = operator.get("controllers")
    if isinstance(controllers, dict):
        controllers.pop("networkingProvisioning", None)

aap = values.get("aap")
if isinstance(aap, dict):
    aap.pop("importAgents", None)
    aap.pop("importBcmAgents", None)
    config_as_code = aap.get("configAsCode")
    if isinstance(config_as_code, dict):
        config_as_code.pop("importAgentsEnabled", None)
        config_as_code.pop("importBcmAgentsEnabled", None)
    instance_groups = aap.get("instanceGroups")
    if isinstance(instance_groups, dict):
        storage_fulfillment = instance_groups.get("storageFulfillment")
        if isinstance(storage_fulfillment, dict):
            secret = storage_fulfillment.get("secret")
            if isinstance(secret, dict):
                for name in ("VAST_ENDPOINT", "VAST_PASSWORD", "VAST_USERNAME"):
                    secret.pop(name, None)
        cluster_fulfillment = instance_groups.get("clusterFulfillment")
        if isinstance(cluster_fulfillment, dict):
            config = cluster_fulfillment.get("config")
            if isinstance(config, dict):
                for name in (
                    "BCM_API_URL",
                    "BCM_DISABLE_BMC_CERT_VERIFICATION",
                    "BCM_VALIDATE_CERTS",
                    "IMPORT_AGENTS_DISABLE_BMC_CERT_VERIFICATION",
                    "IMPORT_AGENTS_INFRAENV_NAME",
                    "IMPORT_AGENTS_NAMESPACE",
                    "IMPORT_AGENTS_PULL_SECRET_NAME",
                ):
                    config.pop(name, None)
                # Older lab releases used an empty DNS_CLASS to disable
                # external DNS; the current schema requires a fully-qualified
                # driver name.
                if config.get("DNS_CLASS") == "":
                    config["DNS_CLASS"] = "dns.noop.dns"

if isinstance(operator, dict):
    stall = operator.get("stall")
    if isinstance(stall, dict):
        stall.pop("workersJoiningByHostType", None)
    fulfillment = operator.get("fulfillment")
    if isinstance(fulfillment, dict):
        fulfillment.pop("tokenFile", None)

metering = values.get("metering")
if isinstance(metering, dict):
    metering.pop("enabled", None)
    metering.pop("reconciliation", None)

# Older lab releases may lack the diskImage required for their default
# ClusterVersion. Backfill it from the selected profile's current values.
profile_cluster_versions = profile_values.get("clusterVersions", {})
profile_versions = {
    version.get("version"): version
    for version in profile_cluster_versions.get("versions", [])
}
cluster_versions = values.get("clusterVersions", {})
for version in cluster_versions.get("versions", []):
    if version.get("default") and "diskImage" not in version:
        current = profile_versions.get(version.get("version"), {})
        if "diskImage" in current:
            version["diskImage"] = current["diskImage"]

service = values.get("service")
if service is not None and not isinstance(service, dict):
    raise SystemExit("Existing service Helm values must be a mapping")
images = service.get("images") if service else None
if images is not None and not isinstance(images, dict):
    raise SystemExit("Existing service image values must be a mapping")
if isinstance(images, dict):
    legacy_pull_policy = images.pop("pullPolicy", None)
    if legacy_pull_policy is not None and legacy_pull_policy not in ("Always", "IfNotPresent", "Never"):
        raise SystemExit("Existing service image pull policy is not supported by the current chart")
    for name in ("service", "envoy"):
        image = images.get(name)
        if isinstance(image, str):
            if "@" in image:
                raise SystemExit(f"Cannot migrate digest-pinned service image {name} automatically")
            colon = image.rfind(":")
            slash = image.rfind("/")
            if colon <= slash or colon == len(image) - 1:
                raise SystemExit(f"Existing service image {name} must include a tag")
            image = {"repository": image[:colon], "tag": image[colon + 1:]}
            images[name] = image
        elif image is not None and not isinstance(image, dict):
            raise SystemExit(f"Existing service image {name} must be a string or mapping")
        if legacy_pull_policy is not None and isinstance(images.get(name), dict):
            images[name].setdefault("pullPolicy", legacy_pull_policy)

path = pathlib.Path(output_path)
path.write_text(yaml.safe_dump(values, sort_keys=False), encoding="utf-8")
os.chmod(path, 0o600)
PY
    UPGRADE_VALUES_FILE="$previous_yaml"
}

tenant_exists() {
    # Ask the private API instead of parsing the CLI's tenant table: the table
    # layout is not a contract and it only lists tenants the CLI login can see,
    # which is not necessarily the tenant this run targets.
    private_api_call osac.private.v1.Tenants/Get \
        "$(jq -cn --arg id "$OSAC_TENANT" '{id: $id}')" >/dev/null 2>&1
}

# Run one private API call through a temporary port-forward. The caller passes
# the fully qualified method and its JSON request; the response goes to stdout.
private_api_call() {
    (
        set -euo pipefail
        local service="$1" request="$2"
        local local_port port_forward_log port_forward_pid="" admin_token
        local attempt

        local_port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')" \
            || return 1
        port_forward_log="${TEMP_DIR}/private-api-port-forward.log"
        cleanup_private_api_port_forward() {
            if [[ -n "$port_forward_pid" ]]; then
                kill "$port_forward_pid" >/dev/null 2>&1 || true
                wait "$port_forward_pid" 2>/dev/null || true
                port_forward_pid=""
            fi
        }
        trap cleanup_private_api_port_forward EXIT

        oc port-forward --address 127.0.0.1 service/fulfillment-internal-api \
            "${local_port}:8001" -n "$OSAC_NAMESPACE" >"$port_forward_log" 2>&1 &
        port_forward_pid=$!
        for ((attempt = 1; attempt <= 30; attempt++)); do
            grep -Fq "Forwarding from 127.0.0.1:${local_port}" "$port_forward_log" && break
            kill -0 "$port_forward_pid" 2>/dev/null || return 1
            sleep 1
        done
        grep -Fq "Forwarding from 127.0.0.1:${local_port}" "$port_forward_log" || return 1

        admin_token="$(oc create token admin -n "$OSAC_NAMESPACE" --duration=10m)" || return 1
        if ! grpcurl -insecure -connect-timeout 5 -max-time 30 -format json -format-error \
            -H "authorization: Bearer ${admin_token}" -d "$request" \
            "127.0.0.1:${local_port}" "$service"; then
            unset admin_token
            return 1
        fi
        unset admin_token
    )
}

# The DNS-1123 name the private API expects for a quota default of a dimension.
quota_default_name() {
    python3 -c 'import re, sys
dimension = sys.argv[1].lower()
base = re.sub(r"[^a-z0-9]+", "-", dimension).strip("-")[:54].rstrip("-")
print(f"limit-{base}" if base else "limit")' "$1"
}

# Quota is enforced in the request path, so a dimension with no default has
# limit 0 and every create is refused. Give the dimensions the shell suites use
# generous defaults; the pytest suites do the same in their session fixture.
seed_quota_defaults() {
    (
        set -euo pipefail
        local value="${OSAC_E2E_QUOTA_DEFAULT:-10000}"
        local local_port port_forward_log port_forward_pid="" admin_token
        local attempt dimension name existing_id

        (($# > 0)) || return 0
        local_port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')" \
            || return 1
        port_forward_log="${TEMP_DIR}/quota-defaults-port-forward.log"
        cleanup_quota_port_forward() {
            if [[ -n "$port_forward_pid" ]]; then
                kill "$port_forward_pid" >/dev/null 2>&1 || true
                wait "$port_forward_pid" 2>/dev/null || true
                port_forward_pid=""
            fi
        }
        trap cleanup_quota_port_forward EXIT
        oc port-forward --address 127.0.0.1 service/fulfillment-internal-api \
            "${local_port}:8001" -n "$OSAC_NAMESPACE" >"$port_forward_log" 2>&1 &
        port_forward_pid=$!
        for ((attempt = 1; attempt <= 30; attempt++)); do
            grep -Fq "Forwarding from 127.0.0.1:${local_port}" "$port_forward_log" && break
            kill -0 "$port_forward_pid" 2>/dev/null || return 1
            sleep 1
        done
        grep -Fq "Forwarding from 127.0.0.1:${local_port}" "$port_forward_log" || return 1

        admin_token="$(oc create token admin -n "$OSAC_NAMESPACE" --duration=10m)" || return 1
        for dimension in "$@"; do
            name="$(quota_default_name "$dimension")"
            existing_id="$(grpcurl -insecure -connect-timeout 5 -max-time 30 -format json \
                -H "authorization: Bearer ${admin_token}" \
                -d "$(jq -cn --arg d "$dimension" '{filter: ("this.spec.dimension == \"" + $d + "\"")}')" \
                "127.0.0.1:${local_port}" osac.private.v1.QuotaDefaultLimits/List \
                | jq -r '.items[0].id // empty')" || return 1
            if [[ -n "$existing_id" ]]; then
                grpcurl -insecure -connect-timeout 5 -max-time 30 -format json \
                    -H "authorization: Bearer ${admin_token}" \
                    -d "$(jq -cn --arg id "$existing_id" --arg v "$value" \
                        '{object: {id: $id, spec: {value: $v}}, updateMask: {paths: ["spec.value"]}}')" \
                    "127.0.0.1:${local_port}" osac.private.v1.QuotaDefaultLimits/Update >/dev/null || return 1
            else
                grpcurl -insecure -connect-timeout 5 -max-time 30 -format json \
                    -H "authorization: Bearer ${admin_token}" \
                    -d "$(jq -cn --arg name "$name" --arg d "$dimension" --arg v "$value" \
                        '{object: {metadata: {name: $name}, spec: {dimension: $d, value: $v}}}')" \
                    "127.0.0.1:${local_port}" osac.private.v1.QuotaDefaultLimits/Create >/dev/null || return 1
            fi
            info "Quota default ${dimension} is at least ${value}"
        done
        unset admin_token
    )
}

ensure_osac_tenant() (
    local local_port port_forward_log admin_token tenant_payload create_succeeded=false
    local port_forward_pid=""
    if tenant_exists; then
        info "Tenant ${OSAC_TENANT} already exists."
        return 0
    fi

    info "Creating the dedicated E2E tenant ${OSAC_TENANT} through the private Tenants API..."
    local_port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
    port_forward_log="${TEMP_DIR}/tenant-port-forward.log"
    trap 'if [[ -n "${port_forward_pid:-}" ]]; then kill "$port_forward_pid" >/dev/null 2>&1 || true; wait "$port_forward_pid" 2>/dev/null || true; fi' EXIT

    oc port-forward --address 127.0.0.1 service/fulfillment-internal-api \
        "${local_port}:8001" -n "$OSAC_NAMESPACE" >"$port_forward_log" 2>&1 &
    port_forward_pid=$!
    for ((attempt = 1; attempt <= 30; attempt++)); do
        grep -Fq "Forwarding from 127.0.0.1:${local_port}" "$port_forward_log" && break
        if ! kill -0 "$port_forward_pid" 2>/dev/null; then
            die "Could not forward the internal Fulfillment API for tenant creation"
        fi
        sleep 1
    done
    grep -Fq "Forwarding from 127.0.0.1:${local_port}" "$port_forward_log" \
        || die "Timed out forwarding the internal Fulfillment API for tenant creation"

    admin_token="$(oc create token admin -n "$OSAC_NAMESPACE" --duration=10m)"
    tenant_payload="$(python3 -c 'import json,sys; print(json.dumps({"object":{"metadata":{"name":sys.argv[1]}}}))' "$OSAC_TENANT")"
    if grpcurl -insecure -H "authorization: Bearer ${admin_token}" -d "$tenant_payload" \
        "127.0.0.1:${local_port}" osac.private.v1.Tenants/Create >/dev/null 2>&1; then
        create_succeeded=true
    fi
    unset admin_token
    kill "$port_forward_pid" >/dev/null 2>&1 || true
    wait "$port_forward_pid" 2>/dev/null || true
    port_forward_pid=""
    tenant_exists || die "Tenant API did not create ${OSAC_TENANT}; inspect Fulfillment service logs"
    if [[ "$create_succeeded" == true ]]; then
        info "Tenant ${OSAC_TENANT} is available."
    else
        info "Tenant ${OSAC_TENANT} was committed; continuing after the API reported an onboarding error."
    fi
)

tenant_private_get() {
    (
        set -euo pipefail
        local tenant_id="$1" local_port port_forward_log port_forward_pid="" admin_token request
        local attempt

        request="$(jq -cn --arg id "$tenant_id" '{id: $id}')" \
            || die "Could not write tenant Get request"
        local_port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')" \
            || die "Could not select a local port for tenant status"
        port_forward_log="${TEMP_DIR}/tenant-get-port-forward.log"
        cleanup_tenant_get_port_forward() {
            if [[ -n "$port_forward_pid" ]]; then
                kill "$port_forward_pid" >/dev/null 2>&1 || true
                wait "$port_forward_pid" 2>/dev/null || true
                port_forward_pid=""
            fi
        }
        trap cleanup_tenant_get_port_forward EXIT

        oc port-forward --address 127.0.0.1 service/fulfillment-internal-api \
            "${local_port}:8001" -n "$OSAC_NAMESPACE" >"$port_forward_log" 2>&1 &
        port_forward_pid=$!
        for ((attempt = 1; attempt <= 30; attempt++)); do
            if grep -Fq "Forwarding from 127.0.0.1:${local_port}" "$port_forward_log"; then
                break
            fi
            if ! kill -0 "$port_forward_pid" 2>/dev/null; then
                return 1
            fi
            sleep 1
        done
        grep -Fq "Forwarding from 127.0.0.1:${local_port}" "$port_forward_log" || return 1

        admin_token="$(oc create token admin -n "$OSAC_NAMESPACE" --duration=10m)" || return 1
        if ! grpcurl -insecure -connect-timeout 5 -max-time 20 -format json -format-error \
            -H "authorization: Bearer ${admin_token}" -d "$request" \
            "127.0.0.1:${local_port}" osac.private.v1.Tenants/Get; then
            unset admin_token
            return 1
        fi
        unset admin_token
    )
}

wait_for_tenant_default_networking() {
    local tenant_json status reason message
    local attempt
    info "Waiting for tenant ${OSAC_TENANT} DefaultNetworkingReady..."
    for ((attempt = 1; attempt <= 720; attempt++)); do
        if ((attempt == 1 || attempt % 6 == 1)); then
            tenant_json="$(tenant_private_get "$OSAC_TENANT")" \
                || die "Fulfillment private API failed while reading tenant ${OSAC_TENANT} readiness"
            if jq -e '
              any(.object.status.conditions[]?;
                .type == "TENANT_CONDITION_TYPE_DEFAULT_NETWORKING_READY"
                and .status == "CONDITION_STATUS_TRUE")' <<<"$tenant_json" >/dev/null; then
                info "Tenant ${OSAC_TENANT} DefaultNetworkingReady is True."
                return 0
            fi
            reason="$(jq -r '[.object.status.conditions[]? | select(.type == "TENANT_CONDITION_TYPE_DEFAULT_NETWORKING_READY") | .reason] | last // ""' <<<"$tenant_json")"
            message="$(jq -r '[.object.status.conditions[]? | select(.type == "TENANT_CONDITION_TYPE_DEFAULT_NETWORKING_READY") | .message] | last // ""' <<<"$tenant_json")"
            status="$(jq -r '.object.status.state // ""' <<<"$tenant_json")"
            if [[ "$reason" == ResourceFailed || "$status" == TENANT_STATE_FAILED ]]; then
                die "Tenant ${OSAC_TENANT} default networking failed: ${message:-${status}}"
            fi
            if ((attempt > 1 && attempt % 12 == 1)); then
                info "Tenant ${OSAC_TENANT} default networking is pending: ${message:-${reason:-unknown}}"
            fi
        fi
        sleep 5
    done
    die "Timed out waiting for tenant ${OSAC_TENANT} DefaultNetworkingReady"
}

# Calls one private Fulfillment RPC. A fresh token and short-lived port-forward
# are used for each call so the token cannot expire during the long VLAN run.
external_ip_pool_rpc() (
    local method="$1" request_file="$2" response_file="$3" error_file="$4"
    local local_port="" port_forward_log="" port_forward_pid="" admin_token=""
    local attempt

    case "$method" in
        Create|Get|Delete|List) ;;
        *)
            printf 'Unsupported ExternalIPPool RPC method: %s\n' "$method" >&2
            return 1
            ;;
    esac
    [[ -f "$request_file" && -d "$TEMP_DIR" ]] || {
        printf 'ExternalIPPool RPC request or temporary directory is missing\n' >&2
        return 1
    }
    : >"$response_file" || return 1
    : >"$error_file" || return 1

    local_port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')" \
        || return 1
    port_forward_log="${TEMP_DIR}/external-ip-pool-${method}-port-forward.log"
    cleanup_external_ip_pool_port_forward() {
        if [[ -n "$port_forward_pid" ]]; then
            kill "$port_forward_pid" >/dev/null 2>&1 || true
            wait "$port_forward_pid" 2>/dev/null || true
            port_forward_pid=""
        fi
    }
    trap cleanup_external_ip_pool_port_forward EXIT

    oc port-forward --address 127.0.0.1 service/fulfillment-internal-api \
        "${local_port}:8001" -n "$OSAC_NAMESPACE" >"$port_forward_log" 2>&1 &
    port_forward_pid=$!
    for ((attempt = 1; attempt <= 30; attempt++)); do
        if grep -Fq "Forwarding from 127.0.0.1:${local_port}" "$port_forward_log"; then
            break
        fi
        if ! kill -0 "$port_forward_pid" 2>/dev/null; then
            cat "$port_forward_log" >&2
            return 1
        fi
        sleep 1
    done
    if ! grep -Fq "Forwarding from 127.0.0.1:${local_port}" "$port_forward_log"; then
        cat "$port_forward_log" >&2
        return 1
    fi

    admin_token="$(oc create token admin -n "$OSAC_NAMESPACE" --duration=10m)" || return 1
    if grpcurl -insecure -connect-timeout 5 -max-time 20 -format json -format-error \
        -H "authorization: Bearer ${admin_token}" -d @ \
        "127.0.0.1:${local_port}" "osac.private.v1.ExternalIPPools/${method}" \
        <"$request_file" >"$response_file" 2>"$error_file"; then
        unset admin_token
        return 0
    fi
    unset admin_token
    return 1
)

external_ip_pool_list_items() {
    jq -ce '
        if . == {} then []
        elif (.items | type) == "array" then .items
        else error("items is not an array")
        end' "$1"
}

cleanup_cli_list_json() {
    local resource="$1" filter="$2" output
    [[ -n "$CLI_BIN" && -x "$CLI_BIN" && -n "$CLI_CONFIG_DIR" && -d "$CLI_CONFIG_DIR" ]] \
        || die "Fulfillment CLI is unavailable for suite cleanup"
    output="$("$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" \
        get "$resource" --filter "$filter" --output json)" \
        || die "Could not list test-owned ${resource} resources for cleanup"
    jq -ce '
      if type == "array" then .
      elif type == "object" and has("id") then [.]
      else error("Fulfillment CLI returned an invalid cleanup list")
      end' <<<"$output"
}

cleanup_subnet_parent_id() {
    jq -er '(.spec.virtual_network // .spec.virtualNetwork) as $parent
      | if ($parent | type) == "string" then $parent else $parent.id end' <<<"$1"
}

cleanup_name_filter() {
    local default_prefix="$1" custom_prefix="$2"
    python3 - "$default_prefix" "$custom_prefix" <<'PY'
import json
import sys

prefixes = [sys.argv[1]]
if sys.argv[2] and sys.argv[2] not in prefixes:
    prefixes.append(sys.argv[2])
print("(" + " || ".join(
    "this.metadata.name.startsWith(" + json.dumps(prefix) + ")"
    for prefix in prefixes
) + ")")
PY
}

cleanup_array_json() {
    if (($# == 0)); then
        printf '[]\n'
    else
        printf '%s\n' "$@" | jq -Rsc 'split("\n") | map(select(length > 0))'
    fi
}

resolve_external_ip_pool_cidr() {
    [[ "$EXTERNAL_IP_POOL_CIDR_RESOLVED" == false ]] || return 0

    local request_file="${TEMP_DIR}/external-ip-pool-cidr-list.request.json"
    local response_file="${TEMP_DIR}/external-ip-pool-cidr-list.response.json"
    local error_file="${TEMP_DIR}/external-ip-pool-cidr-list.error.json"
    local pool_items pool_cidrs selected_cidr
    jq -n '{filter:"this.metadata.tenant == \"shared\""}' >"$request_file" \
        || die "Could not write shared ExternalIPPool CIDR lookup request"
    if ! external_ip_pool_rpc List "$request_file" "$response_file" "$error_file"; then
        cat "$error_file" >&2
        die "Could not inspect shared ExternalIPPool CIDRs before the E2E run"
    fi
    pool_items="$(external_ip_pool_list_items "$response_file")" \
        || die "Private Fulfillment List returned an invalid ExternalIPPool response"
    pool_cidrs="$(jq -ce '[.[] | {name:(.metadata.name // "unknown"),cidrs:.spec.cidrs}]' \
        <<<"$pool_items")" \
        || die "Could not read CIDRs from existing shared ExternalIPPools"
    if ! selected_cidr="$(EXTERNAL_POOL_LIST_JSON="$pool_cidrs" \
        python3 - "$EXTERNAL_IP_POOL_CIDR_EXPLICIT" "$EXTERNAL_IP_POOL_CIDR" <<'PY'
import ipaddress
import json
import os
import sys

explicit, requested = sys.argv[1:]
pools = json.loads(os.environ["EXTERNAL_POOL_LIST_JSON"])
existing = []
for pool in pools:
    cidrs = pool.get("cidrs")
    if not isinstance(cidrs, list):
        raise SystemExit(f"shared ExternalIPPool {pool.get('name', 'unknown')} has no CIDR list")
    for value in cidrs:
        try:
            network = ipaddress.ip_network(value, strict=True)
        except (TypeError, ValueError) as error:
            raise SystemExit(f"shared ExternalIPPool has invalid CIDR {value!r}") from error
        existing.append((pool.get("name", "unknown"), network))

if explicit == "true":
    try:
        candidate = ipaddress.ip_network(requested, strict=True)
    except ValueError as error:
        raise SystemExit(f"EXTERNAL_IP_POOL_CIDR must be a canonical CIDR: {error}") from error
    if not isinstance(candidate, ipaddress.IPv4Network) or str(candidate) != requested:
        raise SystemExit("EXTERNAL_IP_POOL_CIDR must be a canonical IPv4 CIDR")
    conflict = next(((name, network) for name, network in existing if candidate.overlaps(network)), None)
    if conflict:
        raise SystemExit(
            f"EXTERNAL_IP_POOL_CIDR {candidate} overlaps existing shared pool "
            f"{conflict[0]} CIDR {conflict[1]}"
        )
else:
    candidate = None
    for option in ipaddress.ip_network("198.18.0.0/15").subnets(new_prefix=24):
        if not any(option.overlaps(network) for _, network in existing):
            candidate = option
            break
    if candidate is None:
        raise SystemExit("No free /24 test CIDR remains in 198.18.0.0/15; set EXTERNAL_IP_POOL_CIDR")

print(candidate)
PY
    )"; then
        return 1
    fi
    EXTERNAL_IP_POOL_CIDR="$selected_cidr"
    EXTERNAL_IP_POOL_CIDR_RESOLVED=true
    info "Selected non-overlapping ExternalIPPool test CIDR ${EXTERNAL_IP_POOL_CIDR}."
}

ensure_bootstrap_external_ip_pool() {
    local list_request="${TEMP_DIR}/bootstrap-pool-list.request.json"
    local list_response="${TEMP_DIR}/bootstrap-pool-list.response.json"
    local list_error="${TEMP_DIR}/bootstrap-pool-list.error.json"
    local create_request="${TEMP_DIR}/bootstrap-pool-create.request.json"
    local create_response="${TEMP_DIR}/bootstrap-pool-create.response.json"
    local create_error="${TEMP_DIR}/bootstrap-pool-create.error.json"
    local pool_items matches count old_cidr old_id old_uid old_job old_pending
    jq -n --arg name "$BOOTSTRAP_EXTERNAL_IP_POOL_NAME" \
        '{filter:("this.metadata.name == \"" + $name + "\" && this.metadata.tenant == \"shared\"")}' \
        >"$list_request" || die "Could not write bootstrap ExternalIPPool lookup request"
    if ! external_ip_pool_rpc List "$list_request" "$list_response" "$list_error"; then
        cat "$list_error" >&2
        die "Could not look up the persistent shared bootstrap ExternalIPPool"
    fi
    pool_items="$(external_ip_pool_list_items "$list_response")" \
        || die "Bootstrap ExternalIPPool lookup returned an invalid response"
    matches="$(jq -ce --arg name "$BOOTSTRAP_EXTERNAL_IP_POOL_NAME" \
        '[.[] | select(.metadata.name == $name and .metadata.tenant == "shared")]' \
        <<<"$pool_items")" \
        || die "Could not parse the persistent bootstrap ExternalIPPool lookup"
    count="$(jq -er 'length' <<<"$matches")"
    if [[ "$count" == 1 ]]; then
        BOOTSTRAP_EXTERNAL_IP_POOL_ID="$(jq -er '.[0].id' <<<"$matches")"
        BOOTSTRAP_EXTERNAL_IP_POOL_CIDR="$(jq -er '.[0].spec.cidrs | select(length == 1) | .[0]' <<<"$matches")"
        jq -e '.[0].spec.ipFamily == "IP_FAMILY_IPV4"' <<<"$matches" >/dev/null \
            || die "Existing bootstrap ExternalIPPool is not IPv4"
    elif [[ "$count" == 0 ]]; then
        local all_pool_cidrs candidate
        all_pool_cidrs="$(jq -ce '[.[] | {name:(.metadata.name // "unknown"),cidrs:.spec.cidrs}]' \
            <<<"$pool_items")" \
            || die "Could not read existing shared ExternalIPPool CIDRs"
        if ! candidate="$(EXTERNAL_POOL_LIST_JSON="$all_pool_cidrs" \
            python3 - "$EXTERNAL_IP_POOL_CIDR_EXPLICIT" "$EXTERNAL_IP_POOL_CIDR" <<'PY'
import ipaddress
import json
import os
import sys

explicit, requested_test_cidr = sys.argv[1:]
reserved = []
for pool in json.loads(os.environ["EXTERNAL_POOL_LIST_JSON"]):
    cidrs = pool.get("cidrs")
    if not isinstance(cidrs, list):
        raise SystemExit(f"shared pool {pool.get('name', 'unknown')} has no CIDR list")
    for value in cidrs:
        try:
            reserved.append(ipaddress.ip_network(value, strict=True))
        except (TypeError, ValueError) as error:
            raise SystemExit(f"shared pool has invalid CIDR {value!r}") from error
if explicit == "true":
    reserved.append(ipaddress.ip_network(requested_test_cidr, strict=True))
for option in ipaddress.ip_network("198.18.0.0/15").subnets(new_prefix=24):
    if not any(option.overlaps(network) for network in reserved):
        print(option)
        break
else:
    raise SystemExit("No free /24 remains for the persistent bootstrap ExternalIPPool")
PY
        )"; then
            die "Could not select an unused bootstrap ExternalIPPool CIDR"
        fi
        BOOTSTRAP_EXTERNAL_IP_POOL_CIDR="$candidate"
        jq -n --arg name "$BOOTSTRAP_EXTERNAL_IP_POOL_NAME" --arg cidr "$candidate" \
            '{object:{metadata:{name:$name,tenant:"shared"},spec:{cidrs:[$cidr],ipFamily:"IP_FAMILY_IPV4"}}}' \
            >"$create_request" || die "Could not write bootstrap ExternalIPPool Create request"
        if ! external_ip_pool_rpc Create "$create_request" "$create_response" "$create_error"; then
            cat "$create_error" >&2
            die "Could not create the persistent shared bootstrap ExternalIPPool"
        fi
        BOOTSTRAP_EXTERNAL_IP_POOL_ID="$(jq -er --arg name "$BOOTSTRAP_EXTERNAL_IP_POOL_NAME" \
            --arg cidr "$BOOTSTRAP_EXTERNAL_IP_POOL_CIDR" '
          .object as $pool
          | select($pool.metadata.name == $name and $pool.metadata.tenant == "shared"
              and $pool.spec.ipFamily == "IP_FAMILY_IPV4" and $pool.spec.cidrs == [$cidr])
          | $pool.id
          | select(type == "string" and test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"))' \
            "$create_response")" \
            || die "Bootstrap ExternalIPPool Create returned an invalid ID"
    else
        die "Expected at most one shared bootstrap ExternalIPPool named ${BOOTSTRAP_EXTERNAL_IP_POOL_NAME}"
    fi

    old_cidr="$EXTERNAL_IP_POOL_CIDR"
    old_id="$EXTERNAL_IP_POOL_ID"
    old_uid="$EXTERNAL_IP_POOL_API_ID"
    old_job="$EXTERNAL_IP_POOL_CREATE_AAP_JOB_ID"
    old_pending="$EXTERNAL_IP_POOL_PENDING_CLEANUP"
    EXTERNAL_IP_POOL_CIDR="$BOOTSTRAP_EXTERNAL_IP_POOL_CIDR"
    EXTERNAL_IP_POOL_ID="$BOOTSTRAP_EXTERNAL_IP_POOL_ID"
    EXTERNAL_IP_POOL_API_ID=""
    EXTERNAL_IP_POOL_CREATE_AAP_JOB_ID=""
    EXTERNAL_IP_POOL_PENDING_CLEANUP=false
    wait_for_external_ip_pool_ready "$BOOTSTRAP_EXTERNAL_IP_POOL_ID" true
    BOOTSTRAP_EXTERNAL_IP_POOL_UID="$EXTERNAL_IP_POOL_API_ID"
    EXTERNAL_IP_POOL_CIDR="$old_cidr"
    EXTERNAL_IP_POOL_ID="$old_id"
    EXTERNAL_IP_POOL_API_ID="$old_uid"
    EXTERNAL_IP_POOL_CREATE_AAP_JOB_ID="$old_job"
    EXTERNAL_IP_POOL_PENDING_CLEANUP="$old_pending"
    info "Persistent bootstrap ExternalIPPool ${BOOTSTRAP_EXTERNAL_IP_POOL_ID} is Ready at ${BOOTSTRAP_EXTERNAL_IP_POOL_CIDR}."
}

external_ip_pool_rpc_error_is_not_found() {
    local response_file
    for response_file in "$@"; do
        [[ -s "$response_file" ]] || continue
        if jq -e '(.code | type == "number") and .code == 5' "$response_file" \
            >/dev/null 2>&1; then
            return 0
        fi
    done
    return 1
}

virtual_network_cr_json() {
    local id="$1"
    local selector json
    selector="$(label_selector "$id")"
    json="$(oc get virtualnetworks -n "$NETWORKING_NAMESPACE" -l "$selector" -o json)" \
        || die "Kubernetes API failed while looking up VirtualNetwork UUID ${id}"
    jq -ce --arg id "$id" --arg tenant "$OSAC_TENANT" --arg namespace "$NETWORKING_NAMESPACE" '
      if (.items | length) != 1 then
        error("expected one VirtualNetwork CR for Fulfillment UUID " + $id)
      else
        .items[0] as $v
        | if $v.metadata.labels["osac.openshift.io/virtualnetwork-uuid"] != $id then
            error("VirtualNetwork UUID label does not match the requested resource")
          elif $v.metadata.annotations["osac.openshift.io/tenant"] != $tenant then
            error("VirtualNetwork tenant annotation does not match the requested tenant")
          elif $v.metadata.namespace != $namespace then
            error("VirtualNetwork CR is outside the configured networking namespace")
          else $v end
      end' <<<"$json"
}

subnet_cr_json() {
    local id="$1" parent_id="$2" selector json
    selector="$(subnet_label_selector "$id")"
    json="$(oc get subnets -n "$NETWORKING_NAMESPACE" -l "$selector" -o json)" \
        || die "Kubernetes API failed while looking up Subnet UUID ${id}"
    jq -ce --arg id "$id" --arg parent "$parent_id" --arg tenant "$OSAC_TENANT" \
        --arg namespace "$NETWORKING_NAMESPACE" '
      if (.items | length) != 1 then
        error("expected one Subnet CR for Fulfillment UUID " + $id)
      else
        .items[0] as $s
        | if $s.metadata.labels["osac.openshift.io/subnet-uuid"] != $id then
            error("Subnet UUID label does not match the requested resource")
          elif $s.metadata.annotations["osac.openshift.io/tenant"] != $tenant then
            error("Subnet tenant annotation does not match the requested tenant")
          elif $parent != "" and $s.spec.virtualNetwork != $parent then
            error("Subnet parent reference does not match its VirtualNetwork")
          elif $s.metadata.namespace != $namespace then
            error("Subnet CR is outside the configured networking namespace")
          else $s end
      end' <<<"$json"
}

network_task_entry() {
    local cr_json="$1" task="$2" manager="${3:-fabric}"
    jq -ce --arg task "$task" --arg manager "$manager" '
      [.status.jobs[]? | select(.task == $task and .manager == $manager)]
      | last // {}' <<<"$cr_json"
}

network_task_job_id() {
    network_task_entry "$1" "$2" "${3:-fabric}" | jq -r '.jobID // ""'
}

network_task_state() {
    network_task_entry "$1" "$2" "${3:-fabric}" | jq -r '.state // ""'
}

network_ready_condition_status() {
    jq -r '[.status.conditions[]? | select(.type == "Ready") | .status] | last // ""' <<<"$1"
}

network_ready_condition_reason() {
    jq -r '[.status.conditions[]? | select(.type == "Ready") | .reason] | last // ""' <<<"$1"
}

external_ip_pool_crs_json() {
    local id="$1" selector json
    selector="$(external_ip_pool_label_selector "$id")"
    json="$(oc get externalippools -n "$NETWORKING_NAMESPACE" -l "$selector" \
        -o json --request-timeout=20s)" || return 1
    jq -ce --arg id "$id" --arg namespace "$NETWORKING_NAMESPACE" '
      if (.items | type) != "array" then
        error("ExternalIPPool list response has no items array")
      elif any(.items[]; .metadata.namespace != $namespace
               or .metadata.labels["osac.openshift.io/externalippool-uuid"] != $id) then
        error("ExternalIPPool list contains a resource with mismatched identity")
      else . end' <<<"$json"
}

external_ip_pool_validate_cr_identity() {
    local cr_json="$1" id="$2"
    jq -e --arg id "$id" --arg namespace "$NETWORKING_NAMESPACE" \
        --arg cidr "$EXTERNAL_IP_POOL_CIDR" '
      (.metadata.namespace == $namespace)
      and (.metadata.labels["osac.openshift.io/externalippool-uuid"] == $id)
      and (.metadata.annotations["osac.openshift.io/tenant"] == "shared")
      and (.metadata.uid | type == "string"
           and test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"))
      and (.status.networkManagers.fabric.name == "agentless_net")
      and (.spec.ipFamily == "IPv4")
      and (.spec.cidrs == [$cidr])' <<<"$cr_json" >/dev/null
}

wait_for_virtual_network_ready() {
    local id="$1"
    local last_state=""
    local description state
    info "Waiting for Fulfillment VirtualNetwork ${id} to become READY..."
    for ((attempt = 1; attempt <= 120; attempt++)); do
        if ! description="$("$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" \
            describe virtualnetwork "$id")"; then
            die "Fulfillment API failed while describing VirtualNetwork ${id}"
        fi
        state="$(awk -F': *' '$1 == "State" {print $2}' <<<"$description")"
        if [[ "$state" != "$last_state" ]]; then
            info "VirtualNetwork ${id} state: ${state:-unknown}"
            last_state="$state"
        fi
        if [[ "$state" == FAILED ]]; then
            printf '%s\n' "$description" >&2
            die "VirtualNetwork ${id} failed provisioning"
        fi
        if [[ "$state" == READY ]]; then
            printf '%s\n' "$description"
            local cr_json ready
            cr_json="$(virtual_network_cr_json "$id")"
            ready="$(network_ready_condition_status "$cr_json")"
            [[ "$ready" == True ]] \
                || die "VirtualNetwork ${id} Fulfillment state is READY but its Ready condition is ${ready:-missing}"
            return 0
        fi
        sleep 5
    done
    printf '%s\n' "$description" >&2
    die "Timed out waiting for VirtualNetwork ${id} to become READY"
}

wait_for_virtual_network_deleted() {
    local id="$1"
    local selector json count
    selector="$(label_selector "$id")"
    for ((attempt = 1; attempt <= 120; attempt++)); do
        json="$(oc get virtualnetworks -n "$NETWORKING_NAMESPACE" -l "$selector" -o json)" \
            || die "Kubernetes API failed while checking deletion of VirtualNetwork UUID ${id}"
        count="$(jq -r '.items | length' <<<"$json")"
        [[ "$count" == 0 ]] && return 0
        sleep 5
    done
    die "Timed out waiting for VirtualNetwork UUID ${id} deletion"
}

wait_for_subnet_ready() {
    local id="$1" parent_id="$2" last_state="" description state
    info "Waiting for Fulfillment Subnet ${id} to become READY..."
    for ((attempt = 1; attempt <= 120; attempt++)); do
        if ! description="$("$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" \
            describe subnet "$id")"; then
            die "Fulfillment API failed while describing Subnet ${id}"
        fi
        state="$(awk -F': *' '$1 == "State" {print $2}' <<<"$description")"
        if [[ "$state" != "$last_state" ]]; then
            info "Subnet ${id} state: ${state:-unknown}"
            last_state="$state"
        fi
        if [[ "$state" == FAILED ]]; then
            printf '%s\n' "$description" >&2
            die "Subnet ${id} failed provisioning"
        fi
        if [[ "$state" == READY ]]; then
            printf '%s\n' "$description"
            local cr_json ready
            cr_json="$(subnet_cr_json "$id" "$parent_id")"
            ready="$(network_ready_condition_status "$cr_json")"
            [[ "$ready" == True ]] \
                || die "Subnet ${id} Fulfillment state is READY but its Ready condition is ${ready:-missing}"
            return 0
        fi
        sleep 5
    done
    printf '%s\n' "$description" >&2
    die "Timed out waiting for Subnet ${id} to become READY"
}

subnet_fulfillment_state() {
    local id="$1" description state
    description="$("$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" \
        describe subnet "$id")" \
        || die "Fulfillment API failed while observing Subnet ${id} ordering"
    state="$(awk -F': *' '$1 == "State" {print $2}' <<<"$description")"
    [[ -n "$state" ]] || die "Fulfillment returned no state for Subnet ${id}"
    printf '%s\n' "$state"
}

wait_for_subnet_cr_created() {
    local id="$1" parent_id="$2" selector json count
    selector="$(subnet_label_selector "$id")"
    for ((attempt = 1; attempt <= 120; attempt++)); do
        json="$(oc get subnets -n "$NETWORKING_NAMESPACE" -l "$selector" \
            -o json --request-timeout=20s)" \
            || die "Kubernetes API failed while waiting for Subnet UUID ${id}"
        count="$(jq -er '.items | length' <<<"$json")" \
            || die "Could not count Subnet CRs for UUID ${id}"
        [[ "$count" -le 1 ]] || die "Found multiple Subnet CRs for UUID ${id}"
        if [[ "$count" == 1 ]]; then
            subnet_cr_json "$id" "$parent_id"
            return 0
        fi
        sleep 2
    done
    die "Timed out waiting for Subnet UUID ${id} CR creation"
}

wait_for_subnet_aap_provision_success() {
    local id="$1" parent_id="$2" job_id="$3" cr_json job_state
    for ((attempt = 1; attempt <= 120; attempt++)); do
        cr_json="$(subnet_cr_json "$id" "$parent_id")"
        job_state="$(network_task_state "$cr_json" create_subnet)"
        case "$job_state" in
            Succeeded)
                assert_provider_key_survived "AAP Subnet job ${job_id}"
                return 0
                ;;
            Failed|Cancelled)
                die "AAP provision job ${job_id} ended in ${job_state} for test Subnet ${id}"
                ;;
        esac
        sleep 2
    done
    die "Timed out waiting for AAP provision job ${job_id} to succeed for Subnet ${id}"
}

wait_for_subnet_deleted() {
    local id="$1" selector current count job_id job_state subnet_cr
    selector="$(subnet_label_selector "$id")"
    for ((attempt = 1; attempt <= 120; attempt++)); do
        current="$(oc get subnets -n "$NETWORKING_NAMESPACE" -l "$selector" -o json)" \
            || die "Kubernetes API failed while checking deletion of Subnet UUID ${id}"
        count="$(jq -r '.items | length' <<<"$current")"
        if [[ "$count" == 0 ]]; then
            return 0
        fi
        subnet_cr="$(jq -c '.items[0]' <<<"$current")"
        job_id="$(network_task_job_id "$subnet_cr" delete_subnet)"
        job_state="$(network_task_state "$subnet_cr" delete_subnet)"
        [[ "$job_state" != Failed && "$job_state" != Cancelled ]] \
            || die "AAP deprovision job failed while deleting test Subnet UUID ${id}"
        [[ -z "$job_id" ]] || LAST_SUBNET_DELETE_AAP_JOB_ID="$job_id"
        sleep 2
    done
    die "Timed out waiting for Subnet UUID ${id} deletion"
}

wait_for_external_ip_pool_ready() {
    local id="$1" allow_allocated="${2:-false}" deadline=$((SECONDS + 600))
    local pool_crs pool_cr pool_count ready provision_job provision_job_id provision_state
    local get_request get_response get_error pool_state
    get_request="${TEMP_DIR}/external-ip-pool-get.request.json"
    get_response="${TEMP_DIR}/external-ip-pool-get.response.json"
    get_error="${TEMP_DIR}/external-ip-pool-get.error.json"
    jq -n --arg id "$id" '{id: $id}' >"$get_request" \
        || die "Could not write ExternalIPPool Get request"

    info "Waiting for ExternalIPPool ${id} to become READY..."
    while ((SECONDS < deadline)); do
        if ! pool_crs="$(external_ip_pool_crs_json "$id")"; then
            die "Kubernetes API failed while looking up ExternalIPPool UUID ${id}"
        fi
        pool_count="$(jq -er '.items | length' <<<"$pool_crs")" \
            || die "Could not count ExternalIPPool CRs for UUID ${id}"
        if [[ "$pool_count" -gt 1 ]]; then
            die "Expected one ExternalIPPool CR for Fulfillment UUID ${id}; found ${pool_count}"
        fi
        if [[ "$pool_count" == 1 ]]; then
            pool_cr="$(jq -c '.items[0]' <<<"$pool_crs")"
            external_ip_pool_validate_cr_identity "$pool_cr" "$id" \
                || die "ExternalIPPool CR identity or spec does not match Fulfillment UUID ${id}"
            EXTERNAL_IP_POOL_API_ID="$id"
            ready="$(network_ready_condition_status "$pool_cr")"
            provision_job="$(network_task_entry "$pool_cr" create_external_ip_pool)"
            provision_job_id="$(jq -r '.jobID // ""' <<<"$provision_job")"
            provision_state="$(jq -r '.state // ""' <<<"$provision_job")"
            [[ -z "$provision_job_id" ]] \
                || EXTERNAL_IP_POOL_CREATE_AAP_JOB_ID="$provision_job_id"
            [[ "$(jq -r '.status.networkManagers.fabric.name // ""' <<<"$pool_cr")" == agentless_net ]] \
                || die "ExternalIPPool ${id} is not assigned to the AgentlessNet Fabric Manager"
            [[ "$provision_state" != Failed && "$provision_state" != Cancelled ]] \
                || die "AAP create_external_ip_pool job ${provision_job_id} ended in ${provision_state} for ExternalIPPool ${id}"

            if [[ "$ready" == True && "$provision_state" == Succeeded \
                && -n "$provision_job_id" ]]; then
                if ! external_ip_pool_rpc Get "$get_request" "$get_response" "$get_error"; then
                    cat "$get_error" >&2
                    die "Fulfillment API failed while reading ExternalIPPool ${id} status"
                fi
                jq -e --arg id "$id" --arg cidr "$EXTERNAL_IP_POOL_CIDR" '
                  .object.id == $id
                  and .object.metadata.tenant == "shared"
                  and .object.spec.ipFamily == "IP_FAMILY_IPV4"
                  and .object.spec.cidrs == [$cidr]' \
                    "$get_response" >/dev/null \
                    || die "Fulfillment ExternalIPPool ${id} response has mismatched identity or spec"
                pool_state="$(jq -r '.object.status.state // ""' "$get_response")"
                case "$pool_state" in
                    EXTERNAL_IP_POOL_STATE_READY)
                        if [[ "$allow_allocated" != true ]]; then
                            jq -e '((.object.status.allocated // 0 | tonumber) == 0)' \
                                "$get_response" >/dev/null \
                                || die "ExternalIPPool ${id} unexpectedly has allocated addresses"
                        fi
                        return 0
                        ;;
                    EXTERNAL_IP_POOL_STATE_FAILED|EXTERNAL_IP_POOL_STATE_DELETE_FAILED)
                        die "Fulfillment ExternalIPPool ${id} entered ${pool_state}"
                        ;;
                esac
            fi
        fi
        sleep 5
    done
    die "Timed out waiting for ExternalIPPool ${id} to become READY"
}

external_ip_pool_state_is_absent() {
    local uid="$1" id="$2" snapshot
    if ! snapshot="$(state_snapshot)"; then
        printf 'Could not read AgentlessNet state while checking ExternalIPPool cleanup\n' >&2
        return 1
    fi
    jq -e --arg uid "$uid" --arg id "$id" '
      .schema_version == 1 and .state_contract == "network-manager-api-id-v1"
      and all(.external_ip_pools[]; .uid != $uid and .fulfillment_id != $id)
      and any(.deleted_resources[]; .kind == "ExternalIPPool" and .api_id == $id)' \
        <<<"$snapshot" >/dev/null 2>&1
}

wait_for_external_ip_pool_removed() {
    local id="$1" uid="$2" deadline=$((SECONDS + 600))
    local pool_crs pool_cr pool_count deprovision_job deprovision_job_id deprovision_state
    local get_request get_response get_error
    get_request="${TEMP_DIR}/external-ip-pool-get.request.json"
    get_response="${TEMP_DIR}/external-ip-pool-get.response.json"
    get_error="${TEMP_DIR}/external-ip-pool-get.error.json"
    jq -n --arg id "$id" '{id: $id}' >"$get_request" \
        || { printf 'Could not write ExternalIPPool Get request\n' >&2; return 1; }

    while ((SECONDS < deadline)); do
        if ! pool_crs="$(external_ip_pool_crs_json "$id")"; then
            printf 'Kubernetes API failed while checking ExternalIPPool UUID %s deletion\n' "$id" >&2
            return 1
        fi
        if ! pool_count="$(jq -er '.items | length' <<<"$pool_crs")"; then
            printf 'Could not count ExternalIPPool CRs for UUID %s\n' "$id" >&2
            return 1
        fi
        if [[ "$pool_count" -gt 1 ]]; then
            printf 'Found multiple ExternalIPPool CRs for UUID %s during deletion\n' "$id" >&2
            return 1
        fi
        if [[ "$pool_count" == 1 ]]; then
            pool_cr="$(jq -c '.items[0]' <<<"$pool_crs")"
            if ! external_ip_pool_validate_cr_identity "$pool_cr" "$id"; then
                printf 'ExternalIPPool CR identity changed during deletion of UUID %s\n' "$id" >&2
                return 1
            fi
            deprovision_job="$(network_task_entry "$pool_cr" delete_external_ip_pool)"
            deprovision_job_id="$(jq -r '.jobID // ""' <<<"$deprovision_job")"
            deprovision_state="$(jq -r '.state // ""' <<<"$deprovision_job")"
            [[ -z "$deprovision_job_id" ]] \
                || EXTERNAL_IP_POOL_DELETE_AAP_JOB_ID="$deprovision_job_id"
            if [[ "$deprovision_state" == Failed || "$deprovision_state" == Cancelled ]]; then
                printf 'AAP deprovision job %s ended in %s for ExternalIPPool %s\n' \
                    "$deprovision_job_id" "$deprovision_state" "$id" >&2
                return 1
            fi
        fi

        if ! external_ip_pool_rpc Get "$get_request" "$get_response" "$get_error"; then
            if ! external_ip_pool_rpc_error_is_not_found "$get_error" "$get_response"; then
                cat "$get_error" >&2
                printf 'Fulfillment API failed while checking ExternalIPPool UUID %s deletion\n' "$id" >&2
                return 1
            fi
            if [[ "$pool_count" == 0 ]] && external_ip_pool_state_is_absent "$uid" "$id"; then
                return 0
            fi
        fi
        sleep 5
    done
    printf 'Timed out waiting for ExternalIPPool UUID %s and its provider state to be deleted\n' "$id" >&2
    return 1
}

wait_for_aap_provision_success() {
    local fulfillment_id="$1" job_id="$2" cr_json job_state
    for ((attempt = 1; attempt <= 180; attempt++)); do
        cr_json="$(virtual_network_cr_json "$fulfillment_id")"
        job_state="$(network_task_state "$cr_json" create_virtual_network)"
        case "$job_state" in
            Succeeded)
                assert_provider_key_survived "AAP VirtualNetwork job ${job_id}"
                return 0
                ;;
            Failed|Cancelled)
                die "AAP provision job ${job_id} ended in ${job_state} for test resource ${fulfillment_id}"
                ;;
        esac
        sleep 2
    done
    die "Timed out waiting for AAP provision job ${job_id} to succeed"
}

external_ip_crs_json() {
    local id="$1" selector
    selector="$(external_ip_label_selector "$id")"
    oc get externalips -n "$NETWORKING_NAMESPACE" -l "$selector" \
        -o json --request-timeout=20s
}

external_ip_cr_json() {
    local id="$1" expected_pool="${2-${EXTERNAL_IP_POOL_ID:-}}" json
    json="$(external_ip_crs_json "$id")" \
        || die "Kubernetes API failed while looking up ExternalIP UUID ${id}"
    jq -ce --arg id "$id" --arg pool "$expected_pool" \
        --arg tenant "$OSAC_TENANT" --arg namespace "$NETWORKING_NAMESPACE" '
      if (.items | length) != 1 then
        error("expected one ExternalIP CR for Fulfillment UUID " + $id)
      else
        .items[0] as $ip
        | if $ip.metadata.labels["osac.openshift.io/externalip-uuid"] != $id then
            error("ExternalIP UUID label does not match the requested resource")
          elif $ip.metadata.annotations["osac.openshift.io/tenant"] != $tenant then
            error("ExternalIP tenant annotation does not match the test tenant")
          elif $ip.status.networkManagers.fabric.name != "agentless_net" then
            error("ExternalIP is not assigned to the AgentlessNet Fabric Manager")
          elif $ip.metadata.namespace != $namespace or ($pool != "" and $ip.spec.pool != $pool) then
            error("ExternalIP namespace or pool does not match the test request")
          else $ip end
      end' <<<"$json"
}

external_ip_attachment_crs_json() {
    local selector
    selector="$(external_ip_attachment_label_selector "$1")"
    oc get externalipattachments -n "$NETWORKING_NAMESPACE" -l "$selector" \
        -o json --request-timeout=20s
}

external_ip_attachment_cr_json() {
    local id="$1" json
    json="$(external_ip_attachment_crs_json "$id")" \
        || die "Kubernetes API failed while looking up ExternalIPAttachment UUID ${id}"
    jq -ce --arg id "$id" --arg tenant "$OSAC_TENANT" \
        --arg namespace "$NETWORKING_NAMESPACE" '
      if (.items | length) != 1 then
        error("expected one ExternalIPAttachment CR for Fulfillment UUID " + $id)
      else
        .items[0] as $attachment
        | if $attachment.metadata.labels["osac.openshift.io/externalipattachment-uuid"] != $id then
            error("ExternalIPAttachment UUID label does not match the requested resource")
          elif $attachment.metadata.annotations["osac.openshift.io/tenant"] != $tenant then
            error("ExternalIPAttachment tenant annotation does not match the test tenant")
          elif $attachment.status.networkManagers.fabric.name != "agentless_net" then
            error("ExternalIPAttachment is not assigned to the AgentlessNet Fabric Manager")
          elif $attachment.metadata.namespace != $namespace then
            error("ExternalIPAttachment is in an unexpected namespace")
          elif ($attachment.metadata.name | startswith("agentless-eip-attach-") | not) then
            error("ExternalIPAttachment is outside the test name scope")
          else $attachment end
      end' <<<"$json"
}

nat_gateway_crs_json() {
    local selector
    selector="$(nat_gateway_label_selector "$1")"
    oc get natgateways -n "$NETWORKING_NAMESPACE" -l "$selector" \
        -o json --request-timeout=20s
}

nat_gateway_cr_json() {
    local id="$1" expected_virtual_network="$2" expected_external_ip="$3" json
    json="$(nat_gateway_crs_json "$id")" \
        || die "Kubernetes API failed while looking up NATGateway UUID ${id}"
    jq -ce --arg id "$id" --arg tenant "$OSAC_TENANT" \
        --arg namespace "$NETWORKING_NAMESPACE" \
        --arg virtual_network "$expected_virtual_network" \
        --arg external_ip "$expected_external_ip" '
      if (.items | length) != 1 then
        error("expected one NATGateway CR for Fulfillment UUID " + $id)
      else
        .items[0] as $gateway
        | if $gateway.metadata.labels["osac.openshift.io/natgateway-uuid"] != $id then
            error("NATGateway UUID label does not match the requested resource")
          elif $gateway.metadata.annotations["osac.openshift.io/tenant"] != $tenant then
            error("NATGateway tenant annotation does not match the test tenant")
          elif $gateway.status.networkManagers.fabric.name != "agentless_net" then
            error("NATGateway is not assigned to the AgentlessNet Fabric Manager")
          elif $gateway.metadata.namespace != $namespace then
            error("NATGateway is in an unexpected namespace")
          elif $gateway.spec.virtualNetwork != $virtual_network
            or $gateway.spec.externalIP != $external_ip then
            error("NATGateway dependency references do not match the test request")
          else $gateway end
      end' <<<"$json"
}

baremetal_instance_crs_json() {
    local selector
    selector="$(baremetal_instance_label_selector "$1")"
    oc get baremetalinstances -A -l "$selector" -o json --request-timeout=20s
}

baremetal_instance_cr_json() {
    local id="$1" json
    json="$(baremetal_instance_crs_json "$id")" \
        || die "Kubernetes API failed while looking up BareMetalInstance UUID ${id}"
    jq -ce --arg id "$id" --arg tenant "$OSAC_TENANT" '
      if (.items | length) != 1 then
        error("expected one BareMetalInstance CR for Fulfillment UUID " + $id)
      else
        .items[0] as $instance
        | if $instance.metadata.labels["osac.openshift.io/baremetalinstance-uuid"] != $id then
            error("BareMetalInstance UUID label does not match the requested resource")
          elif $instance.metadata.annotations["osac.openshift.io/tenant"] != $tenant then
            error("BareMetalInstance tenant annotation does not match the test tenant")
          elif ($instance.metadata.name | startswith("agentless-eip-bmi-") | not) then
            error("BareMetalInstance is outside the test name scope")
          else $instance end
      end' <<<"$json"
}

external_ip_attachment_state_entry() {
    local uid="$1" fulfillment_id="$2"
    save_current_state
    jq -ceS --arg uid "$uid" --arg id "$fulfillment_id" '
      [.external_ip_attachments[] | select(.uid == $uid and .fulfillment_id == $id)]
      | if length == 1 then .[0] else error("expected one saved ExternalIPAttachment") end' \
        "$CURRENT_STATE_FILE"
}

write_synthetic_external_ip_attachment_attach_vars() {
    local attachment_id="$1" attachment_uid="$2" attachment_name="$3"
    local external_ip_id="$4" external_ip_uid="$5" external_ip_name="$6" external_address="$7"
    local subnet_id="$8" subnet_uid="$9" subnet_name="${10}" subnet_cidr="${11}"
    local virtual_network_id="${12}" virtual_network_uid="${13}" virtual_network_name="${14}"
    local tenant="${15}" namespace="${16}" target_id="${17}" target_uid="${18}"
    local target_name="${19}" target_namespace="${20}" target_ip="${21}" output_file="${22}"
    local external_interface="${23}" eip_cr manager_name manager_role
    eip_cr="$(external_ip_cr_json "$external_ip_id")" || return 1
    manager_name="$(jq -er '.status.networkManagers.fabric.name' <<<"$eip_cr")" || return 1
    manager_role="$(jq -er '.status.networkManagers.fabric.ansibleRole' <<<"$eip_cr")" || return 1
    jq -n --arg id "$attachment_id" --arg uid "$attachment_uid" --arg name "$attachment_name" \
        --arg namespace "$namespace" --arg tenant "$tenant" \
        --arg manager "$manager_name" --arg role "$manager_role" \
        --arg eip_id "$external_ip_id" --arg eip_address "$external_address" \
        --arg subnet_id "$subnet_id" --arg vn_id "$virtual_network_id" \
        --arg target_ip "$target_ip" '
      {osac_job_vars:{
        task:"attach_external_ip",
        manager:{name:$manager,type:"fabric",ansible_role:$role},
        resource:{apiVersion:"osac.openshift.io/v1alpha1",kind:"ExternalIPAttachment",id:$id,
          metadata:{name:$name,namespace:$namespace,uid:$uid,generation:1},spec:{}},
        tenant:$tenant,
        external_ip:{id:$eip_id,address:$eip_address},
        destination:{address:$target_ip,routing_domain:{type:"tenant_virtual_network",
          virtual_network_id:$vn_id,subnet_id:$subnet_id}}
      }}' >"$output_file" || return 1
    chmod 0600 "$output_file"
}

write_synthetic_external_ip_attachment_detach_vars() {
    local entry="$1" output_file="$2" external_ip_id manager_name manager_role
    external_ip_id="$(jq -er '.payload.context.external_ip.id' <<<"$entry")" || return 1
    manager_name="agentless_net"
    manager_role="osac.templates.agentless_net"
    jq -n --argjson entry "$entry" --arg role "$manager_role" --arg manager "$manager_name" '
      {osac_job_vars:{
        task:"detach_external_ip",
        manager:{name:$manager,type:"fabric",ansible_role:$role},
        resource:{apiVersion:"osac.openshift.io/v1alpha1",kind:"ExternalIPAttachment",
          id:$entry.fulfillment_id,
          metadata:{name:("agentless-eip-attach-" + ($entry.fulfillment_id[0:8])),
            namespace:$entry.payload.provider.namespace_name,uid:$entry.uid,generation:1},spec:{}},
        tenant:$entry.tenant_id,
        external_ip:$entry.payload.context.external_ip,
        destination:$entry.payload.context.destination
      }}' >"$output_file" || return 1
    chmod 0600 "$output_file"
}

run_synthetic_external_ip_attachment_attach_job() {
    local attachment_id="$1" attachment_uid="$2" attachment_name="$3"
    local external_ip_id="$4" external_ip_uid="$5" external_ip_name="$6" external_address="$7"
    local output_file="$8" extra_vars result_file job_id
    extra_vars="${output_file}.extra-vars.json"
    AAP_JOB_RESULT_SEQUENCE=$((AAP_JOB_RESULT_SEQUENCE + 1))
    result_file="${output_file}.result-${AAP_JOB_RESULT_SEQUENCE}.json"
    write_synthetic_external_ip_attachment_attach_vars \
        "$attachment_id" "$attachment_uid" "$attachment_name" \
        "$external_ip_id" "$external_ip_uid" "$external_ip_name" "$external_address" \
        "$EXTERNAL_IP_ATTACHMENT_SUBNET_ID" "$EXTERNAL_IP_ATTACHMENT_SUBNET_API_ID" \
        "$EXTERNAL_IP_ATTACHMENT_SUBNET_NAME" "$EXTERNAL_IP_ATTACHMENT_SUBNET_CIDR" \
        "$FIRST_FULFILLMENT_ID" "$FIRST_API_ID" "$FIRST_CR_NAME" \
        "$OSAC_TENANT" "$NETWORKING_NAMESPACE" \
        "$EXTERNAL_IP_SYNTHETIC_TARGET_ID" "$EXTERNAL_IP_SYNTHETIC_TARGET_UID" \
        "$EXTERNAL_IP_SYNTHETIC_TARGET_NAME" "$OSAC_BMAAS_NAMESPACE" \
        "$EXTERNAL_IP_SYNTHETIC_TARGET_IP" "$extra_vars" \
        "$EXTERNAL_IP_UPLINK_INTERFACE" || return 1
    run_agentless_net_aap_job attach_external_ip "$extra_vars" "$result_file" || return 1
    job_id="$(jq -er '.job_id' "$result_file")" || return 1
    LAST_EXTERNAL_IP_ATTACHMENT_JOB_ID="$job_id"
    LAST_EXTERNAL_IP_ATTACHMENT_PROVISION_JOB_ID="$job_id"
}

run_synthetic_external_ip_attachment_detach_job() {
    local entry="$1" output_file="$2" extra_vars result_file job_id
    extra_vars="${output_file}.extra-vars.json"
    AAP_JOB_RESULT_SEQUENCE=$((AAP_JOB_RESULT_SEQUENCE + 1))
    result_file="${output_file}.result-${AAP_JOB_RESULT_SEQUENCE}.json"
    write_synthetic_external_ip_attachment_detach_vars "$entry" "$extra_vars" || return 1
    run_agentless_net_aap_job detach_external_ip "$extra_vars" "$result_file" || return 1
    job_id="$(jq -er '.job_id' "$result_file")" || return 1
    LAST_EXTERNAL_IP_ATTACHMENT_JOB_ID="$job_id"
}

synthetic_external_ip_attachment_remove_created_id() {
    local id="$1" index
    for index in "${!CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_IDS[@]}"; do
        if [[ "${CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_IDS[$index]}" == "$id" ]]; then
            unset 'CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_IDS[index]'
            unset 'CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_UIDS[index]'
        fi
    done
}

attach_synthetic_external_ip_attachment() {
    local attachment_id attachment_uid attachment_name output_file entry
    attachment_id="$(python3 -c 'import uuid; print(uuid.uuid4())')"
    attachment_uid="$attachment_id"
    attachment_name="agentless-eip-attach-${attachment_id:0:8}"
    output_file="${TEMP_DIR}/${attachment_name}-attach"
    CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_IDS+=("$attachment_id")
    CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_UIDS+=("$attachment_uid")
    run_synthetic_external_ip_attachment_attach_job \
        "$attachment_id" "$attachment_uid" "$attachment_name" \
        "$1" "$2" "$3" "$4" "$output_file" \
        || die "AAP could not attach synthetic target to ExternalIP $1"
    entry="$(external_ip_attachment_state_entry "$attachment_uid" "$attachment_id")" \
        || die "AAP attach job did not persist synthetic ExternalIPAttachment state"
    jq -e --arg id "$attachment_id" --arg tenant "$OSAC_TENANT" \
        --arg eip_id "$1" --arg address "$4" \
        --arg vn_id "$FIRST_FULFILLMENT_ID" --arg subnet_id "$EXTERNAL_IP_ATTACHMENT_SUBNET_ID" \
        --arg target_ip "$EXTERNAL_IP_SYNTHETIC_TARGET_IP" '
      .uid == $id and .fulfillment_id == $id and .tenant_id == $tenant
      and .external_ip_uid == $eip_id and .external_address == $address
      and .virtual_network_uid == $vn_id and .subnet_uid == $subnet_id
      and .phase == "ready"
      and .payload.context.external_ip.id == $eip_id
      and .payload.context.external_ip.address == $address
      and .payload.context.destination.address == $target_ip
      and .payload.context.destination.routing_domain.virtual_network_id == $vn_id
      and .payload.context.destination.routing_domain.subnet_id == $subnet_id
    ' <<<"$entry" >/dev/null \
        || die "Synthetic ExternalIPAttachment provider state does not match the generic task input"
    LAST_EXTERNAL_IP_ATTACHMENT_ID="$attachment_id"
    LAST_EXTERNAL_IP_ATTACHMENT_UID="$attachment_uid"
    LAST_EXTERNAL_IP_ATTACHMENT_GENERATION=1
    LAST_EXTERNAL_IP_ATTACHMENT_PROVISION_JOB_ID="$LAST_EXTERNAL_IP_ATTACHMENT_JOB_ID"
    LAST_EXTERNAL_IP_ATTACHMENT_STATE="$entry"
}

detach_synthetic_external_ip_attachment() {
    local id="$1" uid="$2" address="$3" entry namespace output_file
    entry="$(external_ip_attachment_state_entry "$uid" "$id")" \
        || die "Synthetic ExternalIPAttachment state is missing before detach"
    jq -e --arg tenant "$OSAC_TENANT" --arg target_ip "$EXTERNAL_IP_SYNTHETIC_TARGET_IP" \
        '.tenant_id == $tenant and .payload.context.destination.address == $target_ip' \
        <<<"$entry" >/dev/null \
        || die "Refusing to detach provider state outside the synthetic test target"
    namespace="$(jq -er '.payload.provider.namespace_name' <<<"$entry")" \
        || die "Synthetic ExternalIPAttachment state has no provider namespace"
    output_file="${TEMP_DIR}/synthetic-eia-${id}-detach"
    run_synthetic_external_ip_attachment_detach_job "$entry" "$output_file" 1 \
        || return 1
    assert_external_ip_attachment_provider_absent "$uid" "$address" "$namespace" \
        || return 1
    synthetic_external_ip_attachment_remove_created_id "$id"
    info "Synthetic ExternalIPAttachment ${id} detached; AAP job ${LAST_EXTERNAL_IP_ATTACHMENT_JOB_ID} removed provider state and rules."
}

external_ip_attachment_remove_created_id() {
    local id="$1" index
    for index in "${!CREATED_EXTERNAL_IP_ATTACHMENT_IDS[@]}"; do
        if [[ "${CREATED_EXTERNAL_IP_ATTACHMENT_IDS[$index]}" == "$id" ]]; then
            unset 'CREATED_EXTERNAL_IP_ATTACHMENT_IDS[index]'
        fi
    done
}

delete_external_ip_attachment_and_verify() {
    local id="$1" uid="$2" address="$3" namespace="$4"
    local output_file="${TEMP_DIR}/delete-external-ip-attachment-${id}.out"
    local hold_finalizer="osac.openshift.io/e2e-hold-external-ip-attachment"
    local operator_finalizer="osac.openshift.io/externalipattachment-finalizer"
    local cr crs count deadline=$((SECONDS + 1800)) job job_id="" job_state generation artifacts validated=false
    cr="$(external_ip_attachment_cr_json "$id")"
    generation="$(jq -er '.metadata.generation' <<<"$cr")" \
        || die "ExternalIPAttachment ${id} has no generation"
    if [[ -z "$(jq -r '.metadata.deletionTimestamp // ""' <<<"$cr")" ]]; then
        if ! jq -e --arg finalizer "$hold_finalizer" \
            '(.metadata.finalizers // []) | index($finalizer) != null' <<<"$cr" >/dev/null; then
            oc patch externalipattachment "$(jq -r '.metadata.name' <<<"$cr")" \
                -n "$NETWORKING_NAMESPACE" --type=json \
                -p="[{\"op\":\"add\",\"path\":\"/metadata/finalizers/-\",\"value\":\"${hold_finalizer}\"}]" >/dev/null
        fi
        cr="$(external_ip_attachment_cr_json "$id")"
        info "Deleting ExternalIPAttachment ${id} through Fulfillment..."
        if ! "$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" \
            delete externalipattachment "$id" >"$output_file" 2>&1; then
            cat "$output_file" >&2
            die "Fulfillment could not delete ExternalIPAttachment ${id}"
        fi
    fi

    while ((SECONDS < deadline)); do
        crs="$(external_ip_attachment_crs_json "$id")" \
            || die "Kubernetes API failed while waiting for ExternalIPAttachment ${id} deletion"
        count="$(jq -er '.items | length' <<<"$crs")" \
            || die "Could not count ExternalIPAttachment CRs for UUID ${id} during deletion"
        [[ "$count" == 1 ]] || {
            printf 'Expected the held ExternalIPAttachment %s to remain until detach validation; found %s CRs\n' \
                "$id" "$count" >&2
            return 1
        }
        cr="$(jq -c '.items[0]' <<<"$crs")"
        job="$(network_task_entry "$cr" detach_external_ip)"
        job_id="$(jq -r '.jobID // ""' <<<"$job")"
        job_state="$(jq -r '.state // ""' <<<"$job")"
        if [[ -n "$job_id" && ( "$job_state" == Failed || "$job_state" == Cancelled ) ]]; then
            printf 'AAP detach job %s ended in %s for ExternalIPAttachment %s; retaining ExternalIP, target, Subnet, and route\n' \
                "$job_id" "$job_state" "$id" >&2
            return 1
        fi
        if [[ -n "$job_id" && "$job_state" == Succeeded ]] \
            && jq -e --arg hold "$hold_finalizer" --arg operator "$operator_finalizer" '
                (.metadata.finalizers // []) as $values
                | ($values | index($hold) != null)
                  and ($values | index($operator) == null)' <<<"$cr" >/dev/null; then
            validated=true
            break
        fi
        sleep 2
    done
    [[ "$validated" == true ]] || {
        printf 'Timed out validating detach for ExternalIPAttachment %s; AAP job %s; next: bash ./vlan-e2e-agentless.sh --cleanup --external-ip\n' \
            "$id" "${job_id:-unknown}" >&2
        return 1
    }
    cr="$(external_ip_attachment_cr_json "$id")"
    oc patch externalipattachment "$(jq -r '.metadata.name' <<<"$cr")" \
        -n "$NETWORKING_NAMESPACE" --type=merge \
        -p="$(jq -c --arg hold "$hold_finalizer" \
            '{metadata:{finalizers:((.metadata.finalizers // []) | map(select(. != $hold)))}}' <<<"$cr")" \
        >/dev/null || return 1

    deadline=$((SECONDS + 600))
    while ((SECONDS < deadline)); do
        crs="$(external_ip_attachment_crs_json "$id")" \
            || { printf 'Could not verify ExternalIPAttachment %s disappearance\n' "$id" >&2; return 1; }
        count="$(jq -er '.items | length' <<<"$crs")" || return 1
        [[ "$count" == 0 ]] && break
        [[ "$count" == 1 ]] || return 1
        sleep 2
    done
    [[ "$count" == 0 ]] || {
        printf 'Timed out waiting for detached ExternalIPAttachment %s to disappear\n' "$id" >&2
        return 1
    }
    assert_external_ip_attachment_provider_absent "$uid" "$address" "$namespace" || return 1
    external_ip_attachment_remove_created_id "$id"
    info "ExternalIPAttachment ${id} is detached; AAP job ${job_id}; provider route, rules, conntrack, and state are absent"
}

prepare_external_ip_test_link() {
    local node_addresses client_addresses route
    node_addresses="$(docker exec "$CONTAINERLAB_NET_NODE" ip -o -4 addr show \
        dev "$EXTERNAL_IP_UPLINK_INTERFACE" | awk '{print $4}')" || return 1
    client_addresses="$(docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" ip -o -4 addr show \
        dev "$EXTERNAL_IP_CLIENT_ROUTE_INTERFACE" | awk '{print $4}')" || return 1

    if [[ -z "$node_addresses" ]]; then
        docker exec "$CONTAINERLAB_NET_NODE" ip address add \
            "${EXTERNAL_IP_TEST_LINK_NODE_ADDRESS}/30" dev "$EXTERNAL_IP_UPLINK_INTERFACE" \
            || return 1
    elif [[ "$node_addresses" != "${EXTERNAL_IP_TEST_LINK_NODE_ADDRESS}/30" ]]; then
        printf 'Unexpected IPv4 address on %s/%s: %s\n' \
            "$CONTAINERLAB_NET_NODE" "$EXTERNAL_IP_UPLINK_INTERFACE" "$node_addresses" >&2
        return 1
    fi

    if [[ -z "$client_addresses" ]]; then
        docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" ip address add \
            "${EXTERNAL_IP_TEST_LINK_CLIENT_ADDRESS}/30" dev "$EXTERNAL_IP_CLIENT_ROUTE_INTERFACE" \
            || return 1
    elif [[ "$client_addresses" != "${EXTERNAL_IP_TEST_LINK_CLIENT_ADDRESS}/30" ]]; then
        printf 'Unexpected IPv4 address on %s/%s: %s\n' \
            "$CONTAINERLAB_UPSTREAM_ROUTER" "$EXTERNAL_IP_CLIENT_ROUTE_INTERFACE" \
            "$client_addresses" >&2
        return 1
    fi

    route="$(docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" ip route get \
        "$EXTERNAL_IP_TEST_LINK_NODE_ADDRESS")" || return 1
    [[ "$route" == *"dev ${EXTERNAL_IP_CLIENT_ROUTE_INTERFACE}"* \
        && "$route" == *"src ${EXTERNAL_IP_TEST_LINK_CLIENT_ADDRESS}"* ]] || {
        printf 'Unexpected route to the AgentlessNet test uplink: %s\n' "$route" >&2
        return 1
    }
    docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" ping -c 3 -W 1 \
        "$EXTERNAL_IP_TEST_LINK_NODE_ADDRESS" >/dev/null || return 1
    info "ExternalIP test client link is ready on ${EXTERNAL_IP_UPLINK_INTERFACE}/${EXTERNAL_IP_CLIENT_ROUTE_INTERFACE}."
}

add_external_ip_client_route() {
    local address="$1" current gateway
    gateway="$EXTERNAL_IP_TEST_LINK_NODE_ADDRESS"
    current="$(docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" ip route show | \
        awk -v destination="$address" '$1 == destination || $1 == destination "/32"')" \
        || return 1
    if [[ -n "$current" ]]; then
        [[ "$(wc -l <<<"$current")" == 1 && "$current" == *" via ${gateway} "* \
            && "$current" == *" dev ${EXTERNAL_IP_CLIENT_ROUTE_INTERFACE}"* ]] \
            || { printf 'Refusing to replace unexpected upstream route for ExternalIP %s: %s\n' "$address" "$current" >&2; return 1; }
    else
        docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" ip route add "${address}/32" \
            via "$gateway" dev "$EXTERNAL_IP_CLIENT_ROUTE_INTERFACE" || return 1
    fi
    EXTERNAL_IP_CLIENT_ROUTE_GATEWAY="$gateway"
    EXTERNAL_IP_CLIENT_ROUTE_ADDRESSES+=("$address")
}

remove_external_ip_client_route() {
    local address="$1" current gateway="$EXTERNAL_IP_TEST_LINK_NODE_ADDRESS" index
    current="$(docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" ip route show | \
        awk -v destination="$address" '$1 == destination || $1 == destination "/32"')" \
        || return 1
    if [[ -n "$current" ]]; then
        [[ "$(wc -l <<<"$current")" == 1 && "$current" == *" via ${gateway} "* \
            && "$current" == *" dev ${EXTERNAL_IP_CLIENT_ROUTE_INTERFACE}"* ]] \
            || { printf 'Refusing to remove unexpected upstream route for ExternalIP %s: %s\n' "$address" "$current" >&2; return 1; }
        docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" ip route del "${address}/32" \
            via "$gateway" dev "$EXTERNAL_IP_CLIENT_ROUTE_INTERFACE" || return 1
        current="$(docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" ip route show | \
            awk -v destination="$address" '$1 == destination || $1 == destination "/32"')" \
            || return 1
        [[ -z "$current" ]] || {
            printf 'Upstream route for ExternalIP %s remains after cleanup\n' "$address" >&2
            return 1
        }
    fi
    for index in "${!EXTERNAL_IP_CLIENT_ROUTE_ADDRESSES[@]}"; do
        if [[ "${EXTERNAL_IP_CLIENT_ROUTE_ADDRESSES[$index]}" == "$address" ]]; then
            unset 'EXTERNAL_IP_CLIENT_ROUTE_ADDRESSES[index]'
        fi
    done
}

probe_external_ip_response() {
    local address="$1"
    docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" wget -q -T 5 -O - \
        "http://${address}:${EXTERNAL_IP_RESPONSE_PORT}/osac-eia-response"
}

wait_for_external_ip_response() {
    local address="$1" deadline=$((SECONDS + 300)) response
    while ((SECONDS < deadline)); do
        if response="$(probe_external_ip_response "$address" 2>/dev/null)" \
            && [[ "$response" == "$EXTERNAL_IP_RESPONSE_TOKEN" ]]; then
            info "External client received the synthetic target response through ExternalIP ${address}."
            return 0
        fi
        sleep 2
    done
    die "ExternalIP ${address} did not return the expected synthetic target response from the upstream-router"
}

prepare_nat_gateway_endpoint() {
    local script_file token_file response
    [[ "$SUITE_USES_NAT_GATEWAY" == true ]] || return 0
    prepare_external_ip_test_link \
        || die "Could not prepare the direct NATGateway test peer link"
    NAT_GATEWAY_ENDPOINT_CONTAINER="osac-natgw-source-endpoint"
    if docker inspect "$NAT_GATEWAY_ENDPOINT_CONTAINER" >/dev/null 2>&1; then
        die "NATGateway test endpoint ${NAT_GATEWAY_ENDPOINT_CONTAINER} already exists; recover the prior run first"
    fi
    NAT_GATEWAY_RESPONSE_TOKEN="osac-natgw-$(python3 -c 'import uuid; print(uuid.uuid4().hex)')"
    token_file="${TEMP_DIR}/nat-gateway-endpoint-token"
    script_file="${TEMP_DIR}/nat-gateway-endpoint-cgi"
    printf '%s' "$NAT_GATEWAY_RESPONSE_TOKEN" >"$token_file"
    chmod 0600 "$token_file"
    cat >"$script_file" <<'CGI'
#!/bin/sh
printf 'Content-Type: application/json\r\n\r\n'
token="$(cat /www/natgw-token)"
printf '{"token":"%s","source_ip":"%s"}\n' "$token" "${REMOTE_ADDR:-}"
CGI
    chmod 0700 "$script_file"
    docker image inspect "$CLIENT_IMAGE" >/dev/null 2>&1 || docker pull "$CLIENT_IMAGE"
    docker run -d --name "$NAT_GATEWAY_ENDPOINT_CONTAINER" \
        --label osac.openshift.io/e2e-owner=agentless-natgateway \
        --network "container:${CONTAINERLAB_UPSTREAM_ROUTER}" \
        "$CLIENT_IMAGE" sh -c 'while true; do sleep 3600; done' >/dev/null \
        || die "Could not start the NATGateway test endpoint container"
    NAT_GATEWAY_ENDPOINT_CREATED_BY_RUN=true
    docker exec "$NAT_GATEWAY_ENDPOINT_CONTAINER" mkdir -p /www/cgi-bin \
        || die "Could not prepare the NATGateway test endpoint document root"
    docker cp "$token_file" "${NAT_GATEWAY_ENDPOINT_CONTAINER}:/www/natgw-token" >/dev/null \
        || die "Could not install the private NATGateway test token"
    docker cp "$script_file" "${NAT_GATEWAY_ENDPOINT_CONTAINER}:/www/cgi-bin/observe" >/dev/null \
        || die "Could not install the NATGateway source-observation endpoint"
    docker exec "$NAT_GATEWAY_ENDPOINT_CONTAINER" chmod 0600 /www/natgw-token
    docker exec "$NAT_GATEWAY_ENDPOINT_CONTAINER" chmod 0700 /www/cgi-bin/observe
    docker exec -d "$NAT_GATEWAY_ENDPOINT_CONTAINER" \
        busybox httpd -f -p "$NAT_GATEWAY_RESPONSE_PORT" -h /www \
        || die "Could not start the NATGateway source-observation endpoint"
    for ((attempt = 1; attempt <= 30; attempt++)); do
        if response="$(docker exec "$NAT_GATEWAY_ENDPOINT_CONTAINER" \
            wget -q -T 5 -O - "http://127.0.0.1:${NAT_GATEWAY_RESPONSE_PORT}/cgi-bin/observe" 2>/dev/null)" \
            && jq -e --arg token "$NAT_GATEWAY_RESPONSE_TOKEN" \
                '.token == $token and (.source_ip | type == "string" and length > 0)' \
                <<<"$response" >/dev/null; then
            info "NATGateway source-observation endpoint is ready on port ${NAT_GATEWAY_RESPONSE_PORT}."
            return 0
        fi
        sleep 2
    done
    die "NATGateway source-observation endpoint did not become ready"
}

probe_nat_gateway_endpoint() {
    local client="$1" external_address="$2" container
    container="$(client_container "$client")"
    docker exec "$container" wget -q -T 5 -O - \
        "http://${EXTERNAL_IP_TEST_LINK_CLIENT_ADDRESS}:${NAT_GATEWAY_RESPONSE_PORT}/cgi-bin/observe"
}

wait_for_nat_gateway_source() {
    local client="$1" external_address="$2" deadline=$((SECONDS + 300)) response
    while ((SECONDS < deadline)); do
        if response="$(probe_nat_gateway_endpoint "$client" "$external_address" 2>/dev/null)" \
            && jq -e --arg token "$NAT_GATEWAY_RESPONSE_TOKEN" \
                --arg source "$external_address" \
                '.token == $token
                 and ((.source_ip | sub("^\\[::ffff:"; "") | sub("\\]$"; "")) == $source)' \
                <<<"$response" >/dev/null; then
            info "Client ${client} reached the endpoint through NATGateway ${external_address}; observed source ${external_address}."
            return 0
        fi
        sleep 2
    done
    die "Client ${client} did not reach the NATGateway endpoint with source ${external_address}"
}

cleanup_nat_gateway_endpoint() {
    local existing_owner network_mode upstream_router_id
    NAT_GATEWAY_ENDPOINT_CONTAINER="${NAT_GATEWAY_ENDPOINT_CONTAINER:-osac-natgw-source-endpoint}"
    if [[ "$NAT_GATEWAY_ENDPOINT_CREATED_BY_RUN" != true ]]; then
        [[ "${CLEANUP_MODE:-false}" == true ]] || return 0
        docker inspect "$NAT_GATEWAY_ENDPOINT_CONTAINER" >/dev/null 2>&1 || return 0
        existing_owner="$(docker inspect -f '{{ index .Config.Labels "osac.openshift.io/e2e-owner" }}' \
            "$NAT_GATEWAY_ENDPOINT_CONTAINER")" || return 1
        network_mode="$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$NAT_GATEWAY_ENDPOINT_CONTAINER")" \
            || return 1
        upstream_router_id="$(docker inspect -f '{{.Id}}' "$CONTAINERLAB_UPSTREAM_ROUTER")" \
            || return 1
        [[ "$existing_owner" == agentless-natgateway \
            && -n "$upstream_router_id" \
            && "$network_mode" == "container:${upstream_router_id}" ]] || {
            printf 'Refusing to remove an endpoint container outside the NATGateway e2e scope\n' >&2
            return 1
        }
    fi
    docker rm -f "$NAT_GATEWAY_ENDPOINT_CONTAINER" >/dev/null \
        || return 1
    NAT_GATEWAY_ENDPOINT_CREATED_BY_RUN=false
    NAT_GATEWAY_ENDPOINT_CONTAINER=""
    NAT_GATEWAY_RESPONSE_TOKEN=""
}

assert_external_ip_attachment_provider_absent() {
    local api_id="$1" address="$2" namespace="$3" state routes nat forwarding conntrack
    state="$(state_snapshot)" || return 1
    if jq -e --arg id "$api_id" 'any(.external_ip_attachments[]; .uid == $id)' <<<"$state" >/dev/null; then
        printf 'ExternalIPAttachment provider row remains for API ID %s\n' "$api_id" >&2
        return 1
    fi
    jq -e --arg id "$api_id" 'any(.deleted_resources[]; .kind == "ExternalIPAttachment" and .api_id == $id)' \
        <<<"$state" >/dev/null || { printf 'ExternalIPAttachment delete tombstone is missing for API ID %s\n' "$api_id" >&2; return 1; }
    routes="$(netnode vtysh -c "show ip route ${address}/32" 2>&1 || true)"
    if grep -Fq "${address}/32" <<<"$routes"; then
        printf 'ExternalIP route %s remains on the network node after detach\n' "$address" >&2
        return 1
    fi
    forwarding="$(netnode iptables -w -t filter -S OSAC-EXTERNAL 2>&1 || true)"
    nat=""
    conntrack=""
    if [[ -n "$namespace" ]]; then
        nat="$(netnode ip netns exec "$namespace" iptables -w -t nat -S PREROUTING 2>&1)" \
            || return 1
        conntrack="$(netnode ip netns exec "$namespace" conntrack -L -f ipv4 2>&1)" \
            || return 1
    fi
    if grep -Fq "osac-eia:${api_id}:" <<<"$nat$forwarding"; then
        printf 'ExternalIPAttachment %s still owns a forwarding or DNAT rule\n' "$api_id" >&2
        return 1
    fi
    if [[ -n "$namespace" ]] && grep -E "(^| )(src|dst)=${address}([[:space:]]|$)" <<<"$conntrack"; then
        printf 'ExternalIP %s conntrack entries remain after detach\n' "$address" >&2
        return 1
    fi
}

external_ip_pool_get_json() {
    local request_file="${TEMP_DIR}/external-ip-pool-status.request.json"
    local response_file="${TEMP_DIR}/external-ip-pool-status.response.json"
    local error_file="${TEMP_DIR}/external-ip-pool-status.error.json"
    jq -n --arg id "$EXTERNAL_IP_POOL_ID" '{id:$id}' >"$request_file" \
        || die "Could not write ExternalIPPool Get request"
    if ! external_ip_pool_rpc Get "$request_file" "$response_file" "$error_file"; then
        cat "$error_file" >&2
        return 1
    fi
    cat "$response_file"
}

external_ip_pool_has_delta() {
    local delta="$1" allocated available response
    allocated=$((EXTERNAL_IP_POOL_INITIAL_ALLOCATED + delta))
    available=$((EXTERNAL_IP_POOL_INITIAL_AVAILABLE - delta))
    response="$(external_ip_pool_get_json)" || return 1
    jq -e --arg id "$EXTERNAL_IP_POOL_ID" --argjson allocated "$allocated" \
        --argjson available "$available" '
      .object.id == $id
      and ((.object.status.allocated // 0) | tonumber) == $allocated
      and ((.object.status.available // 0) | tonumber) == $available' \
        <<<"$response" >/dev/null
}

external_ip_pool_wait_for_delta() {
    local delta="$1" deadline=$((SECONDS + 600))
    while ((SECONDS < deadline)); do
        if external_ip_pool_has_delta "$delta"; then
            return 0
        fi
        sleep 2
    done
    die "ExternalIPPool counters did not reach allocated=$((EXTERNAL_IP_POOL_INITIAL_ALLOCATED + delta)) and available=$((EXTERNAL_IP_POOL_INITIAL_AVAILABLE - delta))"
}

external_ip_state_entry() {
    local uid="$1" fulfillment_id="$2"
    save_current_state
    jq -ceS --arg uid "$uid" --arg id "$fulfillment_id" '
      [.external_ips[] | select(.uid == $uid and .fulfillment_id == $id)]
      | if length == 1 then .[0] else error("expected one saved ExternalIP reservation") end' \
      "$CURRENT_STATE_FILE"
}

external_ip_assert_result() {
    local artifacts="$1" address="$2"
    jq -e --arg address "$address" \
        '.osac_result.external_ip.address == $address' <<<"$artifacts" >/dev/null
}

external_ip_assert_replay_result() {
    local task_input="$1" result_file="$2" uid="$3" address="$4" artifacts
    jq -e --arg uid "$uid" '.resource.id == $uid' <<<"$task_input" >/dev/null \
        || return 1
    artifacts="$(jq -ce '.artifacts | select(type == "object")' "$result_file")" \
        || return 1
    external_ip_assert_result "$artifacts" "$address"
}

external_ip_assert_state() {
    local entry="$1" uid="$2" fulfillment_id="$3" tenant_id="$4" pool_uid="$5" address="$6"
    jq -e --arg uid "$uid" --arg id "$fulfillment_id" --arg tenant "$tenant_id" \
        --arg pool "$pool_uid" --arg address "$address" '
      .uid == $uid
      and .fulfillment_id == $id
      and .tenant_id == $tenant
      and .pool_uid == $pool
      and .address == $address' <<<"$entry" >/dev/null \
        || die "AgentlessNet ExternalIP reservation does not match the CR and pool"
}

external_ip_assert_state_absent() {
    local api_id="$1" fulfillment_id="$2"
    save_current_state
    jq -e --arg id "$fulfillment_id" '
      all(.external_ips[]; .uid != $id and .fulfillment_id != $id)
      and any(.deleted_resources[]; .kind == "ExternalIP" and .api_id == $id)' \
        "$CURRENT_STATE_FILE" >/dev/null \
        || die "Released ExternalIP ${fulfillment_id} remains in provider state"
}

external_ip_aap_job_artifacts() (
    local job_id="$1" route token
    route="$(oc get route osac-aap -n "$OSAC_NAMESPACE" -o jsonpath='{.spec.host}')" \
        || return 1
    token="$(oc exec deployment/osac-operator -n "$OSAC_NAMESPACE" -- \
        sh -c 'printf %s "$OSAC_AAP_TOKEN"' 2>/dev/null)" \
        || return 1
    [[ -n "$route" && -n "$token" ]] || return 1
    AAP_API_ROUTE="https://$route" AAP_API_TOKEN="$token" \
        AAP_API_CA_FILE="$AAP_API_CA_FILE" \
        python3 - "$job_id" <<'PY'
import json
import os
import ssl
import sys
import urllib.request

base = os.environ["AAP_API_ROUTE"].rstrip("/") + "/api/controller/v2"
token = os.environ["AAP_API_TOKEN"]
context = ssl.create_default_context(cafile=os.environ["AAP_API_CA_FILE"])
job_id = sys.argv[1]
request = urllib.request.Request(
    f"{base}/jobs/{job_id}/",
    headers={"Authorization": f"Bearer {token}"},
)
with urllib.request.urlopen(request, context=context, timeout=20) as response:
    job = json.load(response)
if job.get("status") != "successful":
    raise SystemExit(f"AAP job {job_id} is not successful")
artifacts = job.get("artifacts")
if not isinstance(artifacts, dict):
    raise SystemExit(f"AAP job {job_id} has no result artifacts")
sys.stdout.write(json.dumps(artifacts, sort_keys=True))
PY
)

nat_gateway_assert_provider_state() {
    local id="$1" api_id="$2" virtual_network_api_id="$3" external_ip_api_id="$4"
    local address="$5" entry
    entry="$(get_nat_gateway_state_entry "$api_id" "$id")" \
        || die "NATGateway ${id} has no unique saved provider row"
    jq -e --arg id "$id" --arg api_id "$api_id" --arg tenant "$OSAC_TENANT" \
        --arg vn_id "$virtual_network_api_id" --arg eip_id "$external_ip_api_id" \
        --arg address "$address" '
      .uid == $api_id
      and .fulfillment_id == $id
      and .tenant_id == $tenant
      and .external_ip_uid == $eip_id
      and .virtual_network_uid == $vn_id
      and .external_address == $address
      and .phase == "ready"
      and .payload.phase == "ready"
      and (.payload | keys | sort) == ["context", "external_address", "external_ip_uid", "fulfillment_id", "phase", "provider", "tenant_id", "uid", "virtual_network_uid"]
      and .payload.context.external_ip.fulfillment_id == $eip_id
      and .payload.context.external_ip.address == $address
      and .payload.context.virtual_network.fulfillment_id == $vn_id
      and .payload.provider.external_interface == "eth2"
      and (.payload.provider.next_hop | type == "string" and length > 0)' \
        <<<"$entry" >/dev/null \
        || die "NATGateway ${id} provider state does not match its current dependencies"
    printf '%s\n' "$entry"
}

nat_gateway_assert_provider_rules() {
    local id="$1" uid="$2" address="$3" entry="$4"
    local namespace namespace_interface next_hop next_hop_address vn_cidr transit_cidr
    local nat_rules forward_rules bypass_rules first_hook forwarding_rules snat_line isolation_line
    local infra_line snat_line_namespace owned count route
    local -a namespace_pair
    namespace="$(jq -er '.payload.provider.namespace_name' <<<"$entry")"
    namespace_interface="$(jq -er '.payload.provider.namespace_interface' <<<"$entry")"
    next_hop="$(jq -er '.payload.provider.next_hop' <<<"$entry")"
    next_hop_address="${next_hop%%/*}"
    vn_cidr="$(jq -er '.payload.context.virtual_network.ipv4_cidr' <<<"$entry")"
    transit_cidr="$(python3 - "$next_hop" <<'PY'
import ipaddress
import sys
print(ipaddress.ip_interface(sys.argv[1]).network)
PY
)" || die "Could not derive the saved NATGateway transit CIDR"
    nat_rules="$(netnode ip netns exec "$namespace" iptables -w -t nat -S POSTROUTING)" \
        || die "Could not inspect NATGateway ${id} namespace SNAT rules"
    mapfile -t namespace_pair < <(awk '$1 == "-A" && $2 == "POSTROUTING" { print; count++; if (count == 2) exit }' <<<"$nat_rules")
    [[ "${#namespace_pair[@]}" == 2 ]] \
        || die "NATGateway ${id} does not have two namespace POSTROUTING rules"
    infra_line="${namespace_pair[0]}"
    snat_line_namespace="${namespace_pair[1]}"
    [[ "$infra_line" == *"-s ${transit_cidr}"* \
        && "$infra_line" == *"-o ${namespace_interface}"* \
        && "$infra_line" == *"osac-ngw:${uid}:infra-bypass"* \
        && "$infra_line" == *"-j ACCEPT"* ]] \
        || die "NATGateway ${id} does not have the ordered transit exemption"
    [[ "$snat_line_namespace" == *"-s ${vn_cidr}"* \
        && "$snat_line_namespace" == *"-o ${namespace_interface}"* \
        && "$snat_line_namespace" == *"osac-ngw:${uid}:snat"* \
        && "$snat_line_namespace" == *"-j SNAT"* \
        && "$snat_line_namespace" == *"--to-source ${address}"* ]] \
        || die "NATGateway ${id} does not have the ordered VN-wide SNAT rule"
    owned="$(grep -F -- "osac-ngw:${uid}:infra-bypass" <<<"$nat_rules" || true)"
    count="$(wc -l <<<"$owned" | tr -d ' ')"
    [[ "$count" == 1 ]] || die "NATGateway ${id} has duplicate transit exemptions"
    owned="$(grep -F -- "osac-ngw:${uid}:snat" <<<"$nat_rules" || true)"
    count="$(wc -l <<<"$owned" | tr -d ' ')"
    [[ "$count" == 1 ]] || die "NATGateway ${id} has duplicate VN-wide SNAT rules"
    forward_rules="$(netnode iptables -w -t filter -S OSAC-SNAT-FORWARD 2>/dev/null || true)"
    owned="$(grep -F -- "osac-ngw:${uid}:forward-" <<<"$forward_rules" || true)"
    count="$(wc -l <<<"$owned" | tr -d ' ')"
    [[ "$count" == 2 ]] || die "NATGateway ${id} does not own exactly two host forwarding rules"
    bypass_rules="$(netnode iptables -w -t nat -S OSAC-SNAT-BYPASS 2>/dev/null || true)"
    owned="$(grep -F -- "osac-ngw:${uid}:bypass" <<<"$bypass_rules" || true)"
    count="$(wc -l <<<"$owned" | tr -d ' ')"
    [[ "$count" == 1 && "$owned" == *"-s ${address}/32"* && "$owned" == *"-j ACCEPT"* ]] \
        || die "NATGateway ${id} does not own exactly one address-scoped MASQUERADE bypass rule"
    first_hook="$(netnode iptables -w -t nat -S POSTROUTING \
        | awk '$1 == "-A" && $2 == "POSTROUTING" && !found {print; found = 1}')"
    [[ "$first_hook" == "-A POSTROUTING -j OSAC-SNAT-BYPASS" ]] \
        || die "NATGateway MASQUERADE bypass hook is not first in host POSTROUTING"
    forwarding_rules="$(netnode iptables -w -t filter -S FORWARD)"
    snat_line="$(grep -nF -- '-A FORWARD -j OSAC-SNAT-FORWARD' <<<"$forwarding_rules" | head -n 1 | cut -d: -f1)"
    [[ -n "$snat_line" ]] || die "NATGateway host forwarding hook is missing"
    isolation_line="$(grep -nF -- '-A FORWARD -j OSAC-VN-ISOLATION' <<<"$forwarding_rules" \
        | head -n 1 | cut -d: -f1 || true)"
    if [[ -n "$isolation_line" && "$snat_line" -ge "$isolation_line" ]]; then
        die "NATGateway forwarding hook is below the VirtualNetwork isolation hook"
    fi
    route="$(netnode vtysh -c "show ip route ${address}/32" 2>&1)" \
        || die "Could not inspect the NATGateway local /32 route"
    [[ "$route" == *"${address}/32"* && "$route" == *"${next_hop_address}"* ]] \
        || die "NATGateway ${id} local /32 route does not use its saved next hop"
}

nat_gateway_assert_transit_exempt() {
    local namespace="$1" host_transit="$2" namespace_transit="$3"
    local port response_file server_pid observed server_script client_script
    local remote_server_script remote_client_script
    port="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
    response_file="${TEMP_DIR}/nat-gateway-transit-probe-${namespace}.txt"
    server_script="${TEMP_DIR}/nat-gateway-transit-server.py"
    client_script="${TEMP_DIR}/nat-gateway-transit-client.py"
    remote_server_script="/tmp/osac-natgw-transit-server-${port}.py"
    remote_client_script="/tmp/osac-natgw-transit-client-${port}.py"
    : >"$response_file"
    cat >"$server_script" <<'PY'
import socket
import sys

host = sys.argv[1].split("/", 1)[0]
port = int(sys.argv[2])
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as server:
    server.settimeout(30)
    server.bind((host, port))
    print("ready", flush=True)
    payload, address = server.recvfrom(128)
    server.sendto(address[0].encode(), address)
PY
    cat >"$client_script" <<'PY'
import socket
import sys

source = sys.argv[1].split("/", 1)[0]
destination = sys.argv[2].split("/", 1)[0]
port = int(sys.argv[3])
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
    client.settimeout(10)
    client.bind((source, 0))
    client.sendto(b"transit-probe", (destination, port))
    observed, _ = client.recvfrom(128)
    print(observed.decode(), flush=True)
PY
    docker cp "$server_script" "${CONTAINERLAB_NET_NODE}:${remote_server_script}" \
        || die "Could not copy the NATGateway transit responder to the network node"
    docker cp "$client_script" "${CONTAINERLAB_NET_NODE}:${remote_client_script}" \
        || die "Could not copy the NATGateway transit client to the network node"
    netnode python3 "$remote_server_script" "$host_transit" "$port" \
        >"$response_file" 2>&1 &
    server_pid=$!
    for _ in {1..30}; do
        grep -Fxq ready "$response_file" && break
        sleep 1
    done
    if ! grep -Fxq ready "$response_file"; then
        cat "$response_file" >&2
        die "NATGateway transit exemption responder did not start"
    fi
    observed="$(netnode ip netns exec "$namespace" python3 "$remote_client_script" \
        "$namespace_transit" "$host_transit" "$port")" \
        || die "NATGateway transit exemption probe failed"
    kill "$server_pid" >/dev/null 2>&1 || true
    wait "$server_pid" >/dev/null 2>&1 || true
    netnode rm -f "$remote_server_script" "$remote_client_script" || true
    [[ "$observed" == "${namespace_transit%%/*}" ]] \
        || die "NATGateway transit traffic was translated from ${namespace_transit} to ${observed}"
    info "NATGateway transit exemption preserved source ${observed}."
}

nat_gateway_assert_provider_absent() {
    local api_id="$1" address="$2" namespace="$3" state nat_rules forward_rules bypass_rules route conntrack
    state="$(state_snapshot)" || return 1
    if jq -e --arg id "$api_id" 'any(.nat_gateways[]; .uid == $id)' <<<"$state" >/dev/null; then
        printf 'NATGateway provider row remains for API ID %s\n' "$api_id" >&2
        return 1
    fi
    jq -e --arg id "$api_id" 'any(.deleted_resources[]; .kind == "NATGateway" and .api_id == $id)' \
        <<<"$state" >/dev/null || { printf 'NATGateway delete tombstone is missing for API ID %s\n' "$api_id" >&2; return 1; }
    nat_rules="$(netnode ip netns exec "$namespace" iptables -w -t nat -S POSTROUTING 2>&1 || true)"
    forward_rules="$(netnode iptables -w -t filter -S OSAC-SNAT-FORWARD 2>&1 || true)"
    bypass_rules="$(netnode iptables -w -t nat -S OSAC-SNAT-BYPASS 2>&1 || true)"
    if grep -Fq -- "osac-ngw:${api_id}:" <<<"$nat_rules$forward_rules$bypass_rules"; then
        printf 'NATGateway rules remain for API ID %s\n' "$api_id" >&2
        return 1
    fi
    route="$(netnode vtysh -c "show ip route ${address}/32" 2>&1 || true)"
    if grep -Fq -- "${address}/32" <<<"$route"; then
        printf 'NATGateway local route %s remains after deletion\n' "$address" >&2
        return 1
    fi
    conntrack="$(netnode ip netns exec "$namespace" conntrack -L -f ipv4 \
        --reply-dst "$address" 2>&1 || true)"
    if grep -Fq -- "reply_dst=${address}" <<<"$conntrack"; then
        printf 'NATGateway conntrack entries remain for address %s\n' "$address" >&2
        return 1
    fi
}

external_ip_validate_address() {
    python3 - "$1" "$EXTERNAL_IP_POOL_CIDR" <<'PY'
import ipaddress
import sys

address = ipaddress.ip_address(sys.argv[1])
pool = ipaddress.ip_network(sys.argv[2], strict=True)
if not isinstance(address, ipaddress.IPv4Address) or str(address) != sys.argv[1] or address not in pool:
    raise SystemExit("ExternalIP result is not a canonical address in the test pool")
PY
}

create_external_ip() {
    local name="$1" output_file="$2" output id create_status=0
    if "$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" \
        create externalip --name "$name" --pool "$EXTERNAL_IP_POOL_ID" \
        >"$output_file" 2>&1; then
        create_status=0
    else
        create_status=$?
    fi
    cat "$output_file" >&2 || return 1
    output="$(cat "$output_file")" || return 1
    id="$(sed -nE 's/.*\(ID: ([0-9a-f-]+)\).*/\1/p' <<<"$output" | tail -n 1)"
    if [[ "$id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
        CREATED_EXTERNAL_IP_IDS+=("$id")
        printf '%s\n' "$id" >"${output_file}.id" || return 1
    fi
    [[ "$id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] \
        || { printf 'Could not parse Fulfillment UUID from CLI create output for %s\n' "$name" >&2; return 1; }
    return "$create_status"
}

wait_for_external_ip_ready() {
    local id="$1" deadline=$((SECONDS + 600))
    local crs count cr ready provision_job job_id job_state address artifacts entry
    info "Waiting for ExternalIP ${id} to become Ready..."
    while ((SECONDS < deadline)); do
        if ! crs="$(external_ip_crs_json "$id")"; then
            die "Kubernetes API failed while looking up ExternalIP UUID ${id}"
        fi
        count="$(jq -er '.items | length' <<<"$crs")" \
            || die "Could not count ExternalIP CRs for UUID ${id}"
        if [[ "$count" == 0 ]]; then
            sleep 2
            continue
        fi
        [[ "$count" == 1 ]] || die "Expected one ExternalIP CR for UUID ${id}; found ${count}"
        cr="$(external_ip_cr_json "$id")"
        ready="$(network_ready_condition_status "$cr")"
        provision_job="$(network_task_entry "$cr" create_external_ip)"
        job_id="$(jq -r '.jobID // ""' <<<"$provision_job")"
        job_state="$(jq -r '.state // ""' <<<"$provision_job")"
        if [[ "$(network_ready_condition_reason "$cr")" == Failed \
            || "$job_state" == Failed || "$job_state" == Cancelled ]]; then
            printf '%s\n' "$cr" >&2
            die "ExternalIP ${id} failed allocation"
        fi
        if [[ "$ready" == True && "$job_state" == Succeeded && -n "$job_id" ]]; then
            address="$(jq -er '.status.address' <<<"$cr")"
            if ! artifacts="$(external_ip_aap_job_artifacts "$job_id")"; then
                die "Could not retrieve allocation artifacts for AAP job ${job_id}"
            fi
            external_ip_assert_result "$artifacts" "$address" \
                || die "AAP allocation artifact does not match ExternalIP ${id}"
            external_ip_validate_address "$address" \
                || die "ExternalIP ${id} has an invalid address"
            entry="$(external_ip_state_entry "$id" "$id")"
            external_ip_assert_state "$entry" "$id" "$id" "$OSAC_TENANT" \
                "$EXTERNAL_IP_POOL_ID" "$address"
            LAST_EXTERNAL_IP_UID="$id"
            LAST_EXTERNAL_IP_ADDRESS="$address"
            LAST_EXTERNAL_IP_PROVISION_JOB_ID="$job_id"
            info "ExternalIP ${id} is Ready at ${address}; AAP job ${job_id}"
            return 0
        fi
        sleep 2
    done
    die "Timed out waiting for ExternalIP ${id} to become Ready"
}

create_nat_gateway() {
    local name="$1" virtual_network_id="$2" external_ip_id="$3" output_file="$4"
    local output id create_status=0
    if "$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" \
        create natgateway --name "$name" --virtual-network "$virtual_network_id" \
        --externalip "$external_ip_id" >"$output_file" 2>&1; then
        create_status=0
    else
        create_status=$?
    fi
    output="$(cat "$output_file")" || return 1
    printf '%s\n' "$output" >&2
    id="$(sed -nE 's/.*\(ID: ([0-9a-f-]+)\).*/\1/p' <<<"$output" | tail -n 1)"
    if [[ "$id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
        CREATED_NAT_GATEWAY_IDS+=("$id")
        printf '%s\n' "$id" >"${output_file}.id" || return 1
    fi
    [[ "$create_status" == 0 && "$id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] \
        || return 1
    return 0
}

nat_gateway_assert_task_input() {
    local gateway_cr="$1" external_ip_cr="$2" virtual_network_cr="$3"
    local id="$4" external_ip_id="$5" virtual_network_id="$6" address generation
    address="$(jq -er '.status.address' <<<"$external_ip_cr")" \
        || die "ExternalIP ${external_ip_id} has no accepted address"
    generation="$(jq -er '.metadata.generation' <<<"$gateway_cr")" \
        || die "NATGateway ${id} has no generation"
    jq -e --arg id "$id" --arg eip "$external_ip_id" --arg vn "$virtual_network_id" \
        --arg address "$address" --argjson generation "$generation" \
        --argjson network "$virtual_network_cr" '
      .status.taskInput.resource.kind == "NATGateway"
      and .status.taskInput.resource.id == $id
      and .status.taskInput.resource.metadata.generation == $generation
      and .status.taskInput.resource.spec == {}
      and .status.taskInput.virtual_network.id == $vn
      and .status.taskInput.virtual_network.spec.ipv4Cidr == $network.spec.ipv4Cidr
      and .status.taskInput.external_ip.id == $eip
      and .status.taskInput.external_ip.address == $address
      and .status.taskInput.nat_gateway_context.external_ip.fulfillment_id == $eip
      and .status.taskInput.nat_gateway_context.external_ip.address == $address
      and .status.taskInput.nat_gateway_context.virtual_network.fulfillment_id == $vn
      and .status.taskInput.nat_gateway_context.virtual_network.ipv4_cidr == $network.spec.ipv4Cidr' \
        <<<"$gateway_cr" >/dev/null \
        || die "NATGateway ${id} stored task input does not match its API-ID dependencies"
}

nat_gateway_wait_for_ready() {
    local id="$1" virtual_network_id="$2" external_ip_id="$3"
    local deadline=$((SECONDS + AAP_JOB_TIMEOUT + 300))
    local crs count cr ready job job_id job_state reason ip_cr vn_cr
    LAST_NAT_GATEWAY_JOB_ID=""
    LAST_NAT_GATEWAY_STATE=""
    while ((SECONDS < deadline)); do
        if ! crs="$(nat_gateway_crs_json "$id")"; then
            die "Kubernetes API failed while looking up NATGateway UUID ${id}"
        fi
        count="$(jq -er '.items | length' <<<"$crs")" \
            || die "Could not count NATGateway CRs for UUID ${id}"
        if [[ "$count" == 0 ]]; then
            sleep 2
            continue
        fi
        [[ "$count" == 1 ]] || die "Expected one NATGateway CR for UUID ${id}; found ${count}"
        cr="$(nat_gateway_cr_json "$id" "$virtual_network_id" "$external_ip_id")"
        ready="$(network_ready_condition_status "$cr")"
        reason="$(network_ready_condition_reason "$cr")"
        job="$(network_task_entry "$cr" create_nat_gateway)"
        job_id="$(jq -r '.jobID // ""' <<<"$job")"
        job_state="$(jq -r '.state // ""' <<<"$job")"
        LAST_NAT_GATEWAY_STATE="$reason"
        if [[ "$reason" == Failed || "$job_state" == Failed || "$job_state" == Cancelled ]]; then
            printf '%s\n' "$cr" >&2
            die "NATGateway ${id} failed provisioning"
        fi
        if [[ "$ready" == True && "$job_state" == Succeeded && -n "$job_id" ]]; then
            ip_cr="$(external_ip_cr_json "$external_ip_id")"
            vn_cr="$(virtual_network_cr_json "$virtual_network_id")"
            nat_gateway_assert_task_input "$cr" "$ip_cr" "$vn_cr" "$id" \
                "$external_ip_id" "$virtual_network_id"
            LAST_NAT_GATEWAY_JOB_ID="$job_id"
            return 0
        fi
        sleep 2
    done
    die "Timed out waiting for NATGateway ${id} to become Ready"
}

nat_gateway_replay_and_verify() {
    local id="$1" virtual_network_id="$2" external_ip_id="$3"
    local cr before_state after_state input_before jobs_before ip_address replay_job_id
    cr="$(nat_gateway_cr_json "$id" "$virtual_network_id" "$external_ip_id")"
    input_before="$(jq -cS '.status.taskInput' <<<"$cr")"
    jobs_before="$(jq -cS '.status.jobs' <<<"$cr")"
    before_state="$(get_nat_gateway_state_entry "$id" "$id")"
    ip_address="$(jq -er '.status.address' <<<"$(external_ip_cr_json "$external_ip_id")")"
    replay_network_task_input "$cr" create_nat_gateway \
        || die "AAP could not replay the stored NATGateway task input"
    replay_job_id="$(jq -er '.job_id' "$LAST_REPLAYED_AAP_RESULT_FILE")"
    cr="$(nat_gateway_cr_json "$id" "$virtual_network_id" "$external_ip_id")"
    [[ "$(jq -cS '.status.taskInput' <<<"$cr")" == "$input_before" \
        && "$(jq -cS '.status.jobs' <<<"$cr")" == "$jobs_before" \
        && "$(network_ready_condition_status "$cr")" == True \
        && "$(jq -er '.status.address' <<<"$(external_ip_cr_json "$external_ip_id")")" == "$ip_address" ]] \
        || die "NATGateway task-input replay changed status, job history, readiness, or ExternalIP"
    after_state="$(get_nat_gateway_state_entry "$id" "$id")"
    jq -e --argjson before "$before_state" '. == $before' <<<"$after_state" >/dev/null \
        || die "NATGateway task-input replay changed its complete saved provider payload"
    LAST_NAT_GATEWAY_REPLAY_JOB_ID="$replay_job_id"
}

delete_nat_gateway_and_verify() {
    local id="$1" virtual_network_id="$2" external_ip_id="$3"
    local gateway_cr k8s_uid address entry namespace crs count job job_id="" job_state deadline task_input eip_cr
    gateway_cr="$(nat_gateway_cr_json "$id" "$virtual_network_id" "$external_ip_id")" \
        || return 1
    k8s_uid="$(jq -er '.metadata.uid' <<<"$gateway_cr")" || return 1
    address="$(jq -er '.status.address' <<<"$(external_ip_cr_json "$external_ip_id")")" || return 1
    task_input="$(jq -cS '.status.taskInput' <<<"$gateway_cr")"
    entry="$(get_nat_gateway_state_entry "$id" "$id")" || return 1
    namespace="$(jq -er '.payload.provider.namespace_name' <<<"$entry")" || return 1
    if [[ -z "$(jq -r '.metadata.deletionTimestamp // ""' <<<"$gateway_cr")" ]]; then
        local output_file="${TEMP_DIR}/delete-nat-gateway-${id}.out"
        if ! "$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" \
            delete natgateway "$id" >"$output_file" 2>&1; then
            cat "$output_file" >&2
            printf 'Fulfillment could not delete test NATGateway %s\n' "$id" >&2
            return 1
        fi
    fi
    deadline=$((SECONDS + AAP_JOB_TIMEOUT + 300))
    while ((SECONDS < deadline)); do
        if ! crs="$(nat_gateway_crs_json "$id")"; then
            printf 'Kubernetes API failed while waiting for NATGateway %s deletion\n' "$id" >&2
            return 1
        fi
        count="$(jq -er '.items | length' <<<"$crs")" || return 1
        [[ "$count" == 0 ]] && break
        [[ "$count" == 1 ]] || { printf 'Found multiple NATGateway CRs for %s\n' "$id" >&2; return 1; }
        gateway_cr="$(jq -c '.items[0]' <<<"$crs")"
        [[ "$(jq -r '.metadata.uid' <<<"$gateway_cr")" == "$k8s_uid" ]] \
            || { printf 'NATGateway %s Kubernetes object identity changed during deletion\n' "$id" >&2; return 1; }
        [[ "$(jq -cS '.status.taskInput' <<<"$gateway_cr")" == "$task_input" ]] \
            || { printf 'NATGateway %s task input changed during deletion\n' "$id" >&2; return 1; }
        job="$(network_task_entry "$gateway_cr" delete_nat_gateway)"
        job_id="$(jq -r '.jobID // ""' <<<"$job")"
        job_state="$(jq -r '.state // ""' <<<"$job")"
        if [[ "$job_state" == Failed || "$job_state" == Cancelled ]]; then
            printf 'NATGateway delete job %s ended in %s; retaining dependencies\n' "$job_id" "$job_state" >&2
            return 1
        fi
        sleep 2
    done
    [[ "$count" == 0 ]] \
        || { printf 'Timed out waiting for NATGateway %s deletion\n' "$id" >&2; return 1; }
    nat_gateway_assert_provider_absent "$id" "$address" "$namespace" || return 1
    eip_cr="$(external_ip_cr_json "$external_ip_id")" || return 1
    [[ "$(network_ready_condition_status "$eip_cr")" == True \
        && "$(jq -r '.status.address' <<<"$eip_cr")" == "$address" ]] \
        || { printf 'ExternalIP %s was released before NATGateway cleanup completed\n' "$external_ip_id" >&2; return 1; }
    LAST_NAT_GATEWAY_CLEANUP_JOB_ID="$job_id"
    local index
    for index in "${!CREATED_NAT_GATEWAY_IDS[@]}"; do
        if [[ "${CREATED_NAT_GATEWAY_IDS[$index]}" == "$id" ]]; then
            unset 'CREATED_NAT_GATEWAY_IDS[index]'
            unset 'CREATED_NAT_GATEWAY_UIDS[index]'
        fi
    done
    info "NATGateway ${id} provider cleanup accepted by AAP task ${job_id}."
}

cleanup_created_nat_gateways() {
    local id crs count cr virtual_network_id external_ip_id
    [[ "${#CREATED_NAT_GATEWAY_IDS[@]}" -gt 0 ]] || return 0
    [[ -n "$CLI_BIN" && -x "$CLI_BIN" && -n "$CLI_CONFIG_DIR" && -d "$CLI_CONFIG_DIR" ]] \
        || return 1
    for id in "${CREATED_NAT_GATEWAY_IDS[@]}"; do
        [[ -n "$id" ]] || continue
        if ! crs="$(nat_gateway_crs_json "$id")"; then
            printf 'Could not inspect NATGateway %s during cleanup\n' "$id" >&2
            return 1
        fi
        count="$(jq -er '.items | length' <<<"$crs")" || return 1
        if [[ "$count" == 0 ]]; then
            local state
            state="$(state_snapshot)" || return 1
            if jq -e --arg id "$id" 'any(.nat_gateways[]; .fulfillment_id == $id)' \
                <<<"$state" >/dev/null; then
                printf 'NATGateway %s is gone from Kubernetes but its provider row remains\n' "$id" >&2
                return 1
            fi
            printf 'NATGateway %s disappeared before its provider cleanup could be verified\n' "$id" >&2
            return 1
        fi
        [[ "$count" == 1 ]] || { printf 'Found multiple NATGateway CRs for %s\n' "$id" >&2; return 1; }
        cr="$(jq -c '.items[0]' <<<"$crs")"
        virtual_network_id="$(jq -er '.spec.virtualNetwork' <<<"$cr")" || return 1
        external_ip_id="$(jq -er '.spec.externalIP' <<<"$cr")" || return 1
        cr="$(nat_gateway_cr_json "$id" "$virtual_network_id" "$external_ip_id")" || return 1
        delete_nat_gateway_and_verify "$id" "$virtual_network_id" "$external_ip_id" || return 1
    done
}

external_ip_remove_created_id() {
    local id="$1" index
    for index in "${!CREATED_EXTERNAL_IP_IDS[@]}"; do
        if [[ "${CREATED_EXTERNAL_IP_IDS[$index]}" == "$id" ]]; then
            unset 'CREATED_EXTERNAL_IP_IDS[index]'
        fi
    done
}

delete_external_ip_and_verify() {
    local id="$1" uid="$2" capacity_delta="$3"
    local output_file="${TEMP_DIR}/delete-external-ip-${id}.out"
    local cr crs count deadline=$((SECONDS + 600)) release_job release_job_id="" job_state
    cr="$(external_ip_cr_json "$id")"
    if [[ -z "$(jq -r '.metadata.deletionTimestamp // ""' <<<"$cr")" ]]; then
        info "Deleting ExternalIP ${id} through Fulfillment..."
        if ! "$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" \
            delete externalip "$id" >"$output_file" 2>&1; then
            cat "$output_file" >&2
            die "Fulfillment could not delete ExternalIP ${id}"
        fi
    fi

    while ((SECONDS < deadline)); do
        if ! crs="$(external_ip_crs_json "$id")"; then
            die "Kubernetes API failed while waiting for ExternalIP ${id} deletion"
        fi
        count="$(jq -er '.items | length' <<<"$crs")" \
            || die "Could not count ExternalIP CRs for UUID ${id} during deletion"
        if [[ "$count" == 0 ]]; then
            break
        fi
        [[ "$count" == 1 ]] || die "Expected one ExternalIP CR for UUID ${id} during deletion"
        cr="$(jq -c '.items[0]' <<<"$crs")"
        release_job="$(network_task_entry "$cr" delete_external_ip)"
        release_job_id="$(jq -r '.jobID // ""' <<<"$release_job")"
        job_state="$(jq -r '.state // ""' <<<"$release_job")"
        if [[ -n "$release_job_id" && ( "$job_state" == Failed || "$job_state" == Cancelled ) ]]; then
            die "AAP release job ${release_job_id} ended in ${job_state} for ExternalIP ${id}"
        fi
        sleep 2
    done
    [[ "$count" == 0 ]] || die "Timed out waiting for ExternalIP ${id} to be removed after cleanup"
    external_ip_assert_state_absent "$uid" "$id"
    external_ip_pool_wait_for_delta "$capacity_delta"
    external_ip_remove_created_id "$id"
    info "ExternalIP ${id} is released and Fulfillment capacity is updated; AAP job ${release_job_id:-unobserved}"
}

run_external_ip_lifecycle() {
    local pool_status initial_total output_file state_after_replay cr task_input_before jobs_before
    pool_status="$(external_ip_pool_get_json)" \
        || die "Could not read test ExternalIPPool capacity"
    initial_total="$(jq -er '.object.status.total | tonumber' <<<"$pool_status")" \
        || die "ExternalIPPool has no total capacity"
    EXTERNAL_IP_POOL_INITIAL_AVAILABLE="$(jq -er '.object.status.available | tonumber' <<<"$pool_status")" \
        || die "ExternalIPPool has no available capacity"
    EXTERNAL_IP_POOL_INITIAL_ALLOCATED="$(jq -er '(.object.status.allocated // 0) | tonumber' <<<"$pool_status")" \
        || die "ExternalIPPool has invalid allocated capacity"
    [[ "$initial_total" -gt 0 && "$EXTERNAL_IP_POOL_INITIAL_ALLOCATED" == 0 ]] \
        || die "ExternalIPPool must start Ready with capacity available and no allocated ExternalIPs"

    output_file="${TEMP_DIR}/create-external-ip-one.out"
    create_external_ip "$EXTERNAL_IP_ONE_NAME" "$output_file" \
        || die "Could not create test ExternalIP ${EXTERNAL_IP_ONE_NAME}"
    EXTERNAL_IP_ONE_ID="$(<"${output_file}.id")"
    external_ip_pool_wait_for_delta 1
    wait_for_external_ip_ready "$EXTERNAL_IP_ONE_ID"
    EXTERNAL_IP_ONE_UID="$LAST_EXTERNAL_IP_UID"
    EXTERNAL_IP_ONE_ADDRESS="$LAST_EXTERNAL_IP_ADDRESS"
    EXTERNAL_IP_ONE_PROVISION_JOB_ID="$LAST_EXTERNAL_IP_PROVISION_JOB_ID"
    EXTERNAL_IP_ONE_STATE="$(external_ip_state_entry "$EXTERNAL_IP_ONE_UID" "$EXTERNAL_IP_ONE_ID")"

    output_file="${TEMP_DIR}/create-external-ip-two.out"
    create_external_ip "$EXTERNAL_IP_TWO_NAME" "$output_file" \
        || die "Could not create test ExternalIP ${EXTERNAL_IP_TWO_NAME}"
    EXTERNAL_IP_TWO_ID="$(<"${output_file}.id")"
    external_ip_pool_wait_for_delta 2
    wait_for_external_ip_ready "$EXTERNAL_IP_TWO_ID"
    EXTERNAL_IP_TWO_UID="$LAST_EXTERNAL_IP_UID"
    EXTERNAL_IP_TWO_ADDRESS="$LAST_EXTERNAL_IP_ADDRESS"
    EXTERNAL_IP_TWO_PROVISION_JOB_ID="$LAST_EXTERNAL_IP_PROVISION_JOB_ID"
    EXTERNAL_IP_TWO_STATE="$(external_ip_state_entry "$EXTERNAL_IP_TWO_UID" "$EXTERNAL_IP_TWO_ID")"
    [[ "$EXTERNAL_IP_ONE_ADDRESS" != "$EXTERNAL_IP_TWO_ADDRESS" ]] \
        || die "Two ExternalIPs received the same address from one pool"
    external_ip_pool_wait_for_delta 2

    info "Replaying ExternalIP ${EXTERNAL_IP_ONE_ID}'s stored create task input..."
    cr="$(external_ip_cr_json "$EXTERNAL_IP_ONE_ID")"
    task_input_before="$(jq -cS '.status.taskInput' <<<"$cr")"
    jobs_before="$(jq -cS '.status.jobs' <<<"$cr")"
    replay_network_task_input "$cr" create_external_ip \
        || die "AAP could not replay the stored ExternalIP task input"
    external_ip_assert_replay_result "$task_input_before" "$LAST_REPLAYED_AAP_RESULT_FILE" \
        "$EXTERNAL_IP_ONE_UID" "$EXTERNAL_IP_ONE_ADDRESS" \
        || die "ExternalIP task replay changed its API ID or reserved address"
    cr="$(external_ip_cr_json "$EXTERNAL_IP_ONE_ID")"
    [[ "$(jq -cS '.status.taskInput' <<<"$cr")" == "$task_input_before" \
        && "$(jq -cS '.status.jobs' <<<"$cr")" == "$jobs_before" \
        && "$(network_ready_condition_status "$cr")" == True ]] \
        || die "ExternalIP task replay changed the stored input, operator history, or Ready condition"
    state_after_replay="$(external_ip_state_entry "$EXTERNAL_IP_ONE_UID" "$EXTERNAL_IP_ONE_ID")"
    [[ "$state_after_replay" == "$EXTERNAL_IP_ONE_STATE" ]] \
        || die "ExternalIP task replay changed its API-ID-owned provider reservation"
    external_ip_pool_wait_for_delta 2

    if [[ "${SUITE_USES_EXTERNAL_IP_ATTACHMENT:-false}" == true ]]; then
        run_external_ip_attachment_lifecycle
    fi

    delete_external_ip_and_verify "$EXTERNAL_IP_ONE_ID" "$EXTERNAL_IP_ONE_UID" 1
    cr="$(external_ip_cr_json "$EXTERNAL_IP_TWO_ID")"
    [[ "$(jq -r '.status.address' <<<"$cr")" == "$EXTERNAL_IP_TWO_ADDRESS" ]] \
        || die "Deleting ExternalIP ${EXTERNAL_IP_ONE_ID} changed its peer address"
    state_after_replay="$(external_ip_state_entry "$EXTERNAL_IP_TWO_UID" "$EXTERNAL_IP_TWO_ID")"
    [[ "$state_after_replay" == "$EXTERNAL_IP_TWO_STATE" ]] \
        || die "Deleting ExternalIP ${EXTERNAL_IP_ONE_ID} changed its peer reservation"

    delete_external_ip_and_verify "$EXTERNAL_IP_TWO_ID" "$EXTERNAL_IP_TWO_UID" 0
    external_ip_pool_wait_for_delta 0
    save_current_state
    assert_baseline_state_unchanged
}

run_external_ip_attachment_lifecycle() {
    local original_job state_after_replay peer_state peer_eip_state entry client="$EXTERNAL_IP_SYNTHETIC_CLIENT"
    [[ -n "$EXTERNAL_IP_SYNTHETIC_TARGET_ID" && -n "$EXTERNAL_IP_SYNTHETIC_TARGET_UID" \
        && -n "$EXTERNAL_IP_SYNTHETIC_TARGET_IP" && -n "$EXTERNAL_IP_ATTACHMENT_SUBNET_API_ID" ]] \
        || die "ExternalIPAttachment lifecycle requires a synthetic DHCP target and Ready Subnet"

    attach_synthetic_external_ip_attachment \
        "$EXTERNAL_IP_ONE_ID" "$EXTERNAL_IP_ONE_UID" "$EXTERNAL_IP_ONE_NAME" "$EXTERNAL_IP_ONE_ADDRESS"
    EXTERNAL_IP_ATTACHMENT_ONE_ID="$LAST_EXTERNAL_IP_ATTACHMENT_ID"
    EXTERNAL_IP_ATTACHMENT_ONE_UID="$LAST_EXTERNAL_IP_ATTACHMENT_UID"
    EXTERNAL_IP_ATTACHMENT_ONE_JOB_ID="$LAST_EXTERNAL_IP_ATTACHMENT_PROVISION_JOB_ID"
    EXTERNAL_IP_ATTACHMENT_ONE_STATE="$LAST_EXTERNAL_IP_ATTACHMENT_STATE"

    attach_synthetic_external_ip_attachment \
        "$EXTERNAL_IP_TWO_ID" "$EXTERNAL_IP_TWO_UID" "$EXTERNAL_IP_TWO_NAME" "$EXTERNAL_IP_TWO_ADDRESS"
    EXTERNAL_IP_ATTACHMENT_TWO_ID="$LAST_EXTERNAL_IP_ATTACHMENT_ID"
    EXTERNAL_IP_ATTACHMENT_TWO_UID="$LAST_EXTERNAL_IP_ATTACHMENT_UID"
    EXTERNAL_IP_ATTACHMENT_TWO_JOB_ID="$LAST_EXTERNAL_IP_ATTACHMENT_PROVISION_JOB_ID"
    EXTERNAL_IP_ATTACHMENT_TWO_STATE="$LAST_EXTERNAL_IP_ATTACHMENT_STATE"

    add_external_ip_client_route "$EXTERNAL_IP_ONE_ADDRESS" \
        || die "Could not add the test-only upstream route for ExternalIP ${EXTERNAL_IP_ONE_ADDRESS}"
    add_external_ip_client_route "$EXTERNAL_IP_TWO_ADDRESS" \
        || die "Could not add the test-only upstream route for peer ExternalIP ${EXTERNAL_IP_TWO_ADDRESS}"
    wait_for_external_ip_response "$EXTERNAL_IP_ONE_ADDRESS"
    wait_for_external_ip_response "$EXTERNAL_IP_TWO_ADDRESS"

    info "Replaying the first synthetic ExternalIPAttachment with the same API ID..."
    original_job="$EXTERNAL_IP_ATTACHMENT_ONE_JOB_ID"
    run_synthetic_external_ip_attachment_attach_job \
        "$EXTERNAL_IP_ATTACHMENT_ONE_ID" "$EXTERNAL_IP_ATTACHMENT_ONE_UID" \
        "$EXTERNAL_IP_ATTACHMENT_ONE_NAME" "$EXTERNAL_IP_ONE_ID" \
        "$EXTERNAL_IP_ONE_UID" "$EXTERNAL_IP_ONE_NAME" "$EXTERNAL_IP_ONE_ADDRESS" \
        "${TEMP_DIR}/synthetic-eia-${EXTERNAL_IP_ATTACHMENT_ONE_ID}-replay" \
        || die "AAP could not replay synthetic ExternalIPAttachment ${EXTERNAL_IP_ATTACHMENT_ONE_ID}"
    [[ "$LAST_EXTERNAL_IP_ATTACHMENT_PROVISION_JOB_ID" != "$original_job" ]] \
        || die "ExternalIPAttachment task replay did not create a new AAP job"
    entry="$(external_ip_attachment_state_entry \
        "$EXTERNAL_IP_ATTACHMENT_ONE_UID" "$EXTERNAL_IP_ATTACHMENT_ONE_ID")"
    state_after_replay="$entry"
    [[ "$state_after_replay" == "$EXTERNAL_IP_ATTACHMENT_ONE_STATE" ]] \
        || die "Synthetic ExternalIPAttachment task replay changed its API-ID-owned provider state"
    wait_for_external_ip_response "$EXTERNAL_IP_ONE_ADDRESS"

    peer_state="$(external_ip_attachment_state_entry \
        "$EXTERNAL_IP_ATTACHMENT_TWO_UID" "$EXTERNAL_IP_ATTACHMENT_TWO_ID")"
    peer_eip_state="$(external_ip_state_entry "$EXTERNAL_IP_TWO_UID" "$EXTERNAL_IP_TWO_ID")"
    detach_synthetic_external_ip_attachment "$EXTERNAL_IP_ATTACHMENT_ONE_ID" \
        "$EXTERNAL_IP_ATTACHMENT_ONE_UID" "$EXTERNAL_IP_ONE_ADDRESS" \
        || die "Synthetic detach failed for ${EXTERNAL_IP_ATTACHMENT_ONE_ID}; retaining EIPs and network resources"
    first_cr="$(external_ip_cr_json "$EXTERNAL_IP_ONE_ID")"
    [[ "$(network_ready_condition_status "$first_cr")" == True \
        && "$(jq -r '.status.address' <<<"$first_cr")" == "$EXTERNAL_IP_ONE_ADDRESS" ]] \
        || die "ExternalIP ${EXTERNAL_IP_ONE_ID} was released before its attachment cleanup completed"
    if probe_external_ip_response "$EXTERNAL_IP_ONE_ADDRESS" >/dev/null 2>&1; then
        die "Detached ExternalIP ${EXTERNAL_IP_ONE_ADDRESS} still reaches the synthetic DHCP client"
    fi
    [[ "$(external_ip_attachment_state_entry \
        "$EXTERNAL_IP_ATTACHMENT_TWO_UID" "$EXTERNAL_IP_ATTACHMENT_TWO_ID")" == "$peer_state" ]] \
        || die "Detaching ExternalIP ${EXTERNAL_IP_ONE_ADDRESS} changed its peer attachment state"
    [[ "$(external_ip_state_entry "$EXTERNAL_IP_TWO_UID" "$EXTERNAL_IP_TWO_ID")" == "$peer_eip_state" ]] \
        || die "Detaching ExternalIP ${EXTERNAL_IP_ONE_ADDRESS} changed its peer ExternalIP state"
    wait_for_external_ip_response "$EXTERNAL_IP_TWO_ADDRESS"

    detach_synthetic_external_ip_attachment "$EXTERNAL_IP_ATTACHMENT_TWO_ID" \
        "$EXTERNAL_IP_ATTACHMENT_TWO_UID" "$EXTERNAL_IP_TWO_ADDRESS" \
        || die "Synthetic peer detach failed for ${EXTERNAL_IP_ATTACHMENT_TWO_ID}; preserving dependent resources"
    if probe_external_ip_response "$EXTERNAL_IP_TWO_ADDRESS" >/dev/null 2>&1; then
        die "Detached peer ExternalIP ${EXTERNAL_IP_TWO_ADDRESS} still reaches the synthetic DHCP client"
    fi
    remove_external_ip_client_route "$EXTERNAL_IP_ONE_ADDRESS" \
        || die "Could not remove the test route for ExternalIP ${EXTERNAL_IP_ONE_ADDRESS}"
    remove_external_ip_client_route "$EXTERNAL_IP_TWO_ADDRESS" \
        || die "Could not remove the test route for ExternalIP ${EXTERNAL_IP_TWO_ADDRESS}"
    detach_dhcp_client "$client"
    info "Synthetic-target ExternalIPAttachment ingress, task replay, peer preservation, and detach checks passed."
}

cleanup_created_external_ips() {
    [[ "${#CREATED_EXTERNAL_IP_IDS[@]}" -gt 0 ]] || return 0
    [[ -n "$CLI_BIN" && -x "$CLI_BIN" && -n "$CLI_CONFIG_DIR" && -d "$CLI_CONFIG_DIR" ]] \
        || return 1

    local id crs count cr uid output_file release_job release_job_id job_state
    local state_file remaining deadline
    for id in "${CREATED_EXTERNAL_IP_IDS[@]}"; do
        if ! crs="$(external_ip_crs_json "$id")"; then
            printf 'Could not read ExternalIP %s while cleaning up\n' "$id" >&2
            return 1
        fi
        count="$(jq -er '.items | length' <<<"$crs")" || return 1
        if [[ "$count" == 1 ]]; then
            cr="$(jq -c '.items[0]' <<<"$crs")"
            uid="$id"
            if [[ -z "$(jq -r '.metadata.deletionTimestamp // ""' <<<"$cr")" ]]; then
                output_file="${TEMP_DIR}/cleanup-external-ip-${id}.out"
                if ! "$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" \
                    delete externalip "$id" >"$output_file" 2>&1; then
                    cat "$output_file" >&2
                    printf 'Could not request cleanup of test ExternalIP %s\n' "$id" >&2
                    return 1
                fi
            fi

            deadline=$((SECONDS + 600))
            while ((SECONDS < deadline)); do
                if ! crs="$(external_ip_crs_json "$id")"; then
                    printf 'Could not read ExternalIP %s while waiting for cleanup\n' "$id" >&2
                    return 1
                fi
                count="$(jq -er '.items | length' <<<"$crs")" || return 1
                [[ "$count" != 0 ]] || break
                [[ "$count" == 1 ]] || return 1
                cr="$(jq -c '.items[0]' <<<"$crs")"
                release_job="$(network_task_entry "$cr" delete_external_ip)"
                release_job_id="$(jq -r '.jobID // ""' <<<"$release_job")"
                job_state="$(jq -r '.state // ""' <<<"$release_job")"
                if [[ "$job_state" == Failed || "$job_state" == Cancelled ]]; then
                    printf 'ExternalIP %s release job ended in %s; preserving resources\n' "$id" "$job_state" >&2
                    return 1
                fi
                sleep 2
            done
            [[ "$count" == 0 ]] || {
                printf 'Timed out waiting for test ExternalIP %s cleanup\n' "$id" >&2
                return 1
            }
        elif [[ "$count" == 0 ]]; then
            uid=""
        else
            printf 'Multiple ExternalIP CRs found for Fulfillment UUID %s\n' "$id" >&2
            return 1
        fi

        state_file="$(state_snapshot)" || return 1
        if jq -e --arg uid "$uid" --arg id "$id" \
            'any(.external_ips[]; .fulfillment_id == $id or ($uid != "" and .uid == $uid))' \
            <<<"$state_file" >/dev/null; then
            printf 'Provider reservation for test ExternalIP %s remains after CR cleanup\n' "$id" >&2
            return 1
        fi
        external_ip_remove_created_id "$id"
        remaining="${#CREATED_EXTERNAL_IP_IDS[@]}"
        deadline=$((SECONDS + 600))
        while ((SECONDS < deadline)); do
            if external_ip_pool_has_delta "$remaining"; then
                break
            fi
            sleep 2
        done
        external_ip_pool_has_delta "$remaining" || {
            printf 'Fulfillment capacity did not return to the expected count after ExternalIP %s cleanup\n' "$id" >&2
            return 1
        }
    done
    return 0
}

cleanup_created_external_ip_attachments() {
    if [[ "${#CREATED_EXTERNAL_IP_ATTACHMENT_IDS[@]}" == 0 \
        && "${#CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_IDS[@]}" == 0 ]]; then
        return 0
    fi
    if [[ "${#CREATED_EXTERNAL_IP_ATTACHMENT_IDS[@]}" -gt 0 ]]; then
        [[ -n "$CLI_BIN" && -x "$CLI_BIN" && -n "$CLI_CONFIG_DIR" && -d "$CLI_CONFIG_DIR" ]] \
            || return 1
    fi
    local id crs count cr uid name eip_id bmi_id eip_crs eip_cr eip_count address
    local state state_rows state_count entry namespace target_selected selected_bmi_id
    for id in "${CREATED_EXTERNAL_IP_ATTACHMENT_IDS[@]}"; do
        crs="$(external_ip_attachment_crs_json "$id")" || return 1
        count="$(jq -er '.items | length' <<<"$crs")" || return 1
        state="$(state_snapshot)" || return 1
        state_rows="$(jq -ce --arg id "$id" \
            '[.external_ip_attachments[] | select(.fulfillment_id == $id)]' <<<"$state")" || return 1
        state_count="$(jq -er 'length' <<<"$state_rows")" || return 1
        if [[ "$count" == 0 ]]; then
            [[ "$state_count" == 0 ]] || {
                printf 'ExternalIPAttachment CR %s is absent while provider state remains; preserving all dependent resources\n' "$id" >&2
                return 1
            }
            external_ip_attachment_remove_created_id "$id"
            continue
        fi
        [[ "$count" == 1 ]] || {
            printf 'Multiple ExternalIPAttachment CRs exist for test UUID %s\n' "$id" >&2
            return 1
        }
        cr="$(external_ip_attachment_cr_json "$id")" || return 1
        uid="$id"
        name="$(jq -er '.metadata.name' <<<"$cr")" || return 1
        eip_id="$(jq -er '.spec.externalIP' <<<"$cr")" || return 1
        bmi_id="$(jq -er '.spec.baremetalInstance' <<<"$cr")" || return 1
        [[ "${CREATED_EXTERNAL_IP_IDS[*]} " == *"${eip_id} "* ]] || {
            printf 'ExternalIPAttachment %s references ExternalIP %s outside this cleanup scope\n' "$id" "$eip_id" >&2
            return 1
        }
        eip_crs="$(external_ip_crs_json "$eip_id")" || return 1
        eip_count="$(jq -er '.items | length' <<<"$eip_crs")" || return 1
        [[ "$eip_count" == 1 ]] || {
            printf 'ExternalIPAttachment %s does not have exactly one ExternalIP CR for %s\n' "$id" "$eip_id" >&2
            return 1
        }
        eip_cr="$(jq -c '.items[0]' <<<"$eip_crs")"
        jq -e --arg id "$eip_id" --arg tenant "$OSAC_TENANT" '
          .metadata.labels["osac.openshift.io/externalip-uuid"] == $id
          and .metadata.annotations["osac.openshift.io/tenant"] == $tenant
          and .status.networkManagers.fabric.name == "agentless_net"
          and (.status.conditions | any(.[]?; .type == "Ready" and .status == "True"))' \
            <<<"$eip_cr" >/dev/null || {
            printf 'ExternalIPAttachment %s refers to an unallocated or out-of-scope ExternalIP %s\n' "$id" "$eip_id" >&2
            return 1
        }
        address="$(jq -er '.status.address' <<<"$eip_cr")" || return 1
        if [[ "$state_count" == 1 ]]; then
            entry="$(jq -c '.[0]' <<<"$state_rows")"
            [[ "$(jq -r '.uid' <<<"$entry")" == "$id" \
                && "$(jq -r '.fulfillment_id' <<<"$entry")" == "$id" ]] || {
                printf 'ExternalIPAttachment %s provider API ID does not match its CR label\n' "$id" >&2
                return 1
            }
            jq -e --arg eip "$eip_id" --arg tenant "$OSAC_TENANT" '
              .external_ip_uid == $eip
              and .tenant_id == $tenant
              and .payload.context.external_ip.id == $eip
              and .payload.context.destination.routing_domain.type == "tenant_virtual_network"
              and (.payload.context.destination.routing_domain.virtual_network_id | type == "string")
              and (.payload.context.destination.routing_domain.subnet_id | type == "string")' \
                <<<"$entry" >/dev/null || {
                printf 'ExternalIPAttachment %s saved destination context is outside the API-ID contract\n' "$id" >&2
                return 1
            }
            namespace="$(jq -er '.payload.provider.namespace_name' <<<"$entry")" || return 1
        else
            target_selected=false
            for selected_bmi_id in "${CREATED_BARE_METAL_INSTANCE_IDS[@]}"; do
                [[ "$selected_bmi_id" == "$bmi_id" ]] && target_selected=true
            done
            [[ "$target_selected" == true ]] || {
                printf 'ExternalIPAttachment %s references BMI %s outside the Fulfillment cleanup scope and has no saved provider identity\n' "$id" "$bmi_id" >&2
                return 1
            }
            namespace=""
        fi
        info "Cleaning ExternalIPAttachment ${id} (${name}) before its ExternalIP or BMI..."
        delete_external_ip_attachment_and_verify "$id" "$id" "$address" "$namespace" || return 1
    done
    cleanup_synthetic_external_ip_attachments
}

cleanup_synthetic_external_ip_attachments() {
    [[ "${#CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_IDS[@]}" -gt 0 ]] || return 0
    local index id uid state rows count entry address namespace output_file
    local external_ip_id selected selected_id
    for index in "${!CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_IDS[@]}"; do
        id="${CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_IDS[$index]}"
        uid="${CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_UIDS[$index]}"
        state="$(state_snapshot)" || return 1
        rows="$(jq -ce --arg uid "$uid" --arg id "$id" \
            '[.external_ip_attachments[] | select(.uid == $uid and .fulfillment_id == $id)]' \
            <<<"$state")" || return 1
        count="$(jq -er 'length' <<<"$rows")" || return 1
        if [[ "$count" == 0 ]]; then
            synthetic_external_ip_attachment_remove_created_id "$id"
            continue
        fi
        [[ "$count" == 1 ]] || {
            printf 'Multiple provider rows exist for synthetic ExternalIPAttachment %s\n' "$id" >&2
            return 1
        }
        entry="$(jq -c '.[0]' <<<"$rows")"
        jq -e --arg tenant "$OSAC_TENANT" --arg id "$id" \
            --arg vn "$FIRST_FULFILLMENT_ID" --arg subnet "$EXTERNAL_IP_ATTACHMENT_SUBNET_ID" \
            --arg destination "$EXTERNAL_IP_SYNTHETIC_TARGET_IP" \
            '.uid == $id and .fulfillment_id == $id and .tenant_id == $tenant
             and .virtual_network_uid == $vn and .subnet_uid == $subnet
             and .payload.context.destination.address == $destination
             and .payload.context.destination.routing_domain.type == "tenant_virtual_network"' \
            <<<"$entry" >/dev/null || {
            printf 'Synthetic ExternalIPAttachment provider row %s is outside this run scope\n' "$id" >&2
            return 1
        }
        external_ip_id="$(jq -er '.payload.context.external_ip.id' <<<"$entry")" \
            || return 1
        selected=false
        for selected_id in "${CREATED_EXTERNAL_IP_IDS[@]}" "${CLEANUP_EIP_IDS[@]}"; do
            [[ -n "$selected_id" && "$selected_id" == "$external_ip_id" ]] && selected=true
        done
        [[ "$selected" == true ]] || {
            printf 'Synthetic ExternalIPAttachment %s references an ExternalIP outside this cleanup scope\n' "$id" >&2
            return 1
        }
        address="$(jq -er '.external_address' <<<"$entry")" || return 1
        namespace="$(jq -er '.payload.provider.namespace_name' <<<"$entry")" || return 1
        output_file="${TEMP_DIR}/synthetic-eia-${id}-cleanup"
        if ! run_synthetic_external_ip_attachment_detach_job "$entry" "$output_file" 1; then
            printf 'AAP detach failed for synthetic ExternalIPAttachment %s; preserving its EIP and network\n' "$id" >&2
            return 1
        fi
        assert_external_ip_attachment_provider_absent "$uid" "$address" "$namespace" \
            || return 1
        synthetic_external_ip_attachment_remove_created_id "$id"
        info "Synthetic ExternalIPAttachment ${id} provider state and forwarding rules are removed."
    done
    return 0
}

remove_external_ip_client_routes() {
    local id crs count address state index
    local -a addresses=("${EXTERNAL_IP_CLIENT_ROUTE_ADDRESSES[@]}" "${CLEANUP_EIP_ADDRESSES[@]}")
    if ((${#addresses[@]} == 0 && ${#CREATED_EXTERNAL_IP_IDS[@]} == 0 && ${#CLEANUP_EIP_IDS[@]} == 0)); then
        return 0
    fi
    for id in "${CREATED_EXTERNAL_IP_IDS[@]}"; do
        crs="$(external_ip_crs_json "$id" 2>/dev/null || true)"
        [[ -n "$crs" ]] || crs='{"items":[]}'
        count="$(jq -r '.items | length' <<<"$crs" 2>/dev/null || printf '0')"
        if [[ "$count" == 1 ]]; then
            address="$(jq -r '.items[0].status.address // ""' <<<"$crs")"
            [[ -z "$address" ]] || addresses+=("$address")
        fi
    done
    state="$(state_snapshot)" || return 1
    for id in "${CLEANUP_EIP_IDS[@]}"; do
        address="$(jq -r --arg id "$id" \
            '[.external_ips[] | select(.fulfillment_id == $id) | .address] | first // ""' <<<"$state")"
        [[ -z "$address" ]] || addresses+=("$address")
    done
    for address in "${addresses[@]}"; do
        [[ -n "$address" ]] || continue
        remove_external_ip_client_route "$address" || return 1
        for index in "${!EXTERNAL_IP_CLIENT_ROUTE_ADDRESSES[@]}"; do
            if [[ "${EXTERNAL_IP_CLIENT_ROUTE_ADDRESSES[$index]}" == "$address" ]]; then
                unset 'EXTERNAL_IP_CLIENT_ROUTE_ADDRESSES[index]'
            fi
        done
    done
    return 0
}

cleanup_created_subnets() {
    local id selector current test_subnets_clean=true
    if [[ -n "$CLI_BIN" && -x "$CLI_BIN" && -n "$CLI_CONFIG_DIR" && -d "$CLI_CONFIG_DIR" ]]; then
        for id in "${CREATED_SUBNET_IDS[@]}"; do
            selector="$(subnet_label_selector "$id")"
            if current="$(oc get subnets -n "$NETWORKING_NAMESPACE" -l "$selector" -o json 2>/dev/null)" \
                && [[ "$(jq -r '.items | length' <<<"$current")" != 0 ]]; then
                info "Cleaning up test-owned Subnet UUID ${id}..."
                if "$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" \
                    delete subnet "$id" >/dev/null 2>&1; then
                    for ((attempt = 1; attempt <= 120; attempt++)); do
                        current="$(oc get subnets -n "$NETWORKING_NAMESPACE" -l "$selector" -o json 2>/dev/null || true)"
                        if [[ -n "$current" ]] && [[ "$(jq -r '.items | length' <<<"$current")" == 0 ]]; then
                            break
                        fi
                        sleep 5
                    done
                else
                    printf 'WARNING: CLI cleanup failed for test-owned Subnet UUID %s\n' "$id" >&2
                fi
            fi
        done
    fi
    for id in "${CREATED_SUBNET_IDS[@]}"; do
        selector="$(subnet_label_selector "$id")"
        if ! current="$(oc get subnets -n "$NETWORKING_NAMESPACE" -l "$selector" -o json 2>/dev/null)" \
            || [[ "$(jq -r '.items | length' <<<"$current")" != 0 ]]; then
            test_subnets_clean=false
        fi
    done
    [[ "$test_subnets_clean" == true ]]
}

cleanup_created_external_ip_pool() {
    [[ "$EXTERNAL_IP_POOL_PENDING_CLEANUP" == true ]] || return 0

    local request_file="${TEMP_DIR}/external-ip-pool-cleanup.request.json"
    local response_file="${TEMP_DIR}/external-ip-pool-cleanup.response.json"
    local error_file="${TEMP_DIR}/external-ip-pool-cleanup.error.json"
    local list_request="${TEMP_DIR}/external-ip-pool-list.request.json"
    local list_response="${TEMP_DIR}/external-ip-pool-list.response.json"
    local list_error="${TEMP_DIR}/external-ip-pool-list.error.json"
    local list_json match_count recovered_id baseline_pools current_pools

    info "Cleaning up the ExternalIPPool created by this run..."

    if [[ -z "$EXTERNAL_IP_POOL_ID" ]]; then
        jq -n --arg name "$EXTERNAL_IP_POOL_NAME" \
            '{filter: ("this.metadata.name == \"" + $name + "\" && this.metadata.tenant == \"shared\"")} ' \
            >"$list_request" || return 1
        if ! external_ip_pool_rpc List "$list_request" "$list_response" "$list_error"; then
            cat "$list_error" >&2
            printf 'Could not recover the ExternalIPPool ID for cleanup\n' >&2
            return 1
        fi
        if ! list_json="$(external_ip_pool_list_items "$list_response")"; then
            printf 'Private Fulfillment List returned an invalid ExternalIPPool response\n' >&2
            return 1
        fi
        match_count="$(jq -er 'length' <<<"$list_json")" || return 1
        if [[ "$match_count" -gt 1 ]]; then
            printf 'Multiple pools use the generated ExternalIPPool name; preserving resources\n' >&2
            return 1
        fi
        if [[ "$match_count" == 0 ]]; then
            if ! current_pools="$(state_snapshot | jq -cS '.external_ip_pools')"; then
                printf 'Could not verify ExternalIPPool provider state during recovery\n' >&2
                return 1
            fi
            if ! baseline_pools="$(jq -cS '.external_ip_pools' "$BASELINE_STATE_FILE")"; then
                printf 'Could not read the baseline ExternalIPPool state\n' >&2
                return 1
            fi
            if [[ "$current_pools" != "$baseline_pools" ]]; then
                printf 'ExternalIPPool state changed but its Fulfillment ID is unknown; preserving provider state\n' >&2
                return 1
            fi
            EXTERNAL_IP_POOL_PENDING_CLEANUP=false
            return 0
        fi
        recovered_id="$(jq -er --arg name "$EXTERNAL_IP_POOL_NAME" \
            '.[0] | select(.metadata.name == $name and .metadata.tenant == "shared") | .id' \
            <<<"$list_json")" || {
            printf 'Private Fulfillment List returned a pool with unexpected ownership metadata\n' >&2
            return 1
        }
        EXTERNAL_IP_POOL_ID="$recovered_id"
    fi

    jq -n --arg id "$EXTERNAL_IP_POOL_ID" '{id: $id}' >"$request_file" || return 1
    if ! external_ip_pool_rpc Delete "$request_file" "$response_file" "$error_file"; then
        if ! external_ip_pool_rpc_error_is_not_found "$error_file" "$response_file"; then
            cat "$error_file" >&2
            printf 'Private Fulfillment could not delete ExternalIPPool %s\n' \
                "$EXTERNAL_IP_POOL_ID" >&2
            return 1
        fi
    fi
    if ! wait_for_external_ip_pool_removed "$EXTERNAL_IP_POOL_ID" \
        "$EXTERNAL_IP_POOL_API_ID"; then
        printf 'ExternalIPPool %s is not fully removed; preserving provider access for recovery\n' \
            "$EXTERNAL_IP_POOL_ID" >&2
        return 1
    fi

    if [[ -n "$EXTERNAL_IP_POOL_DELETE_AAP_JOB_ID" ]]; then
        info "AAP ExternalIPPool delete job ID: ${EXTERNAL_IP_POOL_DELETE_AAP_JOB_ID}"
    fi
    EXTERNAL_IP_POOL_PENDING_CLEANUP=false
    if [[ "${CLEANUP_MODE:-false}" == true ]]; then
        local index
        for index in "${!CLEANUP_PENDING_POOL_IDS[@]}"; do
            if [[ "${CLEANUP_PENDING_POOL_IDS[$index]}" == "$EXTERNAL_IP_POOL_ID" ]]; then
                unset 'CLEANUP_PENDING_POOL_IDS[index]'
            fi
        done
    fi
    return 0
}

cleanup_provisioning_vlan() {
    "$AAP_DIR/.venv/bin/python" - "$TEMP_DIR/inventory.yml" <<'PY'
import pathlib
import sys
import yaml

inventory = yaml.safe_load(pathlib.Path(sys.argv[1]).read_text())
value = inventory["all"]["vars"]["agentless_net_provisioning_network"]["vlan_id"]
if not isinstance(value, int) or not 1 <= value <= 4094:
    raise SystemExit("invalid AgentlessNet provisioning VLAN")
print(value)
PY
}

cleanup_interrupted_dhcp_clients() {
    [[ "$SUITE_USES_SUBNET_DHCP" == true ]] || return 0

    local all_names labeled_names container client prefix recovery_dir label_dir
    local runner_label client_label prefix_label
    local container_mac saved_mac attachment_file resource_json api_id attachment_uid subnet_ref
    local selected_subnet candidate_subnet link previous_prefix candidate
    local switch_vlan_json provisioning_vlan
    local duplicate
    local -a containers=() matching_dirs=()
    local -A selected_containers=()

    CLEANUP_CLIENTS_COMPLETE=false
    labeled_names="$(docker ps -a --filter label=io.osac.e2e.runner=vlan-e2e \
        --format '{{.Names}}')" \
        || die "Could not list Step 5 DHCP client containers"
    all_names="$(docker ps -a --format '{{.Names}}')" \
        || die "Could not inspect local containers for interrupted DHCP clients"
    while IFS= read -r container; do
        [[ -n "$container" ]] || continue
        [[ -z "${selected_containers[$container]:-}" ]] || continue
        if grep -Fxq -- "$container" <<<"$labeled_names"; then
            selected_containers["$container"]=true
            containers+=("$container")
            continue
        fi
        if [[ "$container" =~ ^(osac(5530|6752)-[0-9]{14})-(a1|a2|b1)$ ]]; then
            selected_containers["$container"]=true
            containers+=("$container")
        fi
    done <<<"$all_names"

    if ((${#containers[@]} == 0)); then
        CLEANUP_CLIENTS_COMPLETE=true
        return 0
    fi

    info "Found ${#containers[@]} interrupted Step 5 DHCP client containers; offboarding them before Subnet cleanup..."
    for container in "${containers[@]}"; do
        if [[ "$container" =~ ^(.+)-(a1|a2|b1)$ ]]; then
            prefix="${BASH_REMATCH[1]}"
            client="${BASH_REMATCH[2]}"
        else
            die "Test DHCP client container ${container} has an invalid name"
        fi

        runner_label="$(docker inspect --format \
            '{{index .Config.Labels "io.osac.e2e.runner"}}' "$container" 2>/dev/null || true)"
        client_label="$(docker inspect --format \
            '{{index .Config.Labels "io.osac.e2e.client"}}' "$container" 2>/dev/null || true)"
        prefix_label="$(docker inspect --format \
            '{{index .Config.Labels "io.osac.e2e.prefix"}}' "$container" 2>/dev/null || true)"
        if [[ "$runner_label" == vlan-e2e ]]; then
            [[ "$client_label" == "$client" && "$prefix_label" == "$prefix" ]] \
                || die "Step 5 client ${container} has mismatched ownership labels"
        else
            [[ "$prefix" =~ ^osac(5530|6752)-[0-9]{14}$ ]] \
                || die "Refusing to clean unlabelled non-E2E client container ${container}"
        fi

        label_dir="$(docker inspect --format \
            '{{index .Config.Labels "io.osac.e2e.run-dir"}}' "$container" 2>/dev/null || true)"
        recovery_dir=""
        if [[ -n "$label_dir" && "$label_dir" != '<no value>' ]]; then
            [[ "$label_dir" == "${TMPDIR:-/tmp}"/osac-6752-vlan-e2e.* \
                || "$label_dir" == /tmp/osac-6752-vlan-e2e.* \
                || "$label_dir" == "${TMPDIR:-/tmp}"/osac-5530-vlan-e2e.* \
                || "$label_dir" == /tmp/osac-5530-vlan-e2e.* ]] \
                && [[ -d "$label_dir" && ! -L "$label_dir" ]] \
                || die "Step 5 client ${container} has an invalid recovery directory label"
            recovery_dir="$label_dir"
        else
            container_mac="$(docker exec "$container" cat /sys/class/net/eth0/address 2>/dev/null || true)"
            container_mac="$(tr '[:upper:]' '[:lower:]' <<<"$container_mac" | tr -d '\r\n')"
            matching_dirs=()
            for candidate in "${TMPDIR:-/tmp}"/osac-6752-vlan-e2e.* "${TMPDIR:-/tmp}"/osac-5530-vlan-e2e.*; do
                [[ -d "$candidate" && ! -L "$candidate" \
                    && -f "$candidate/client-${client}.mac" ]] || continue
                saved_mac="$(tr '[:upper:]' '[:lower:]' \
                    <"$candidate/client-${client}.mac" | tr -d '\r\n')"
                [[ -n "$container_mac" && "$saved_mac" == "$container_mac" ]] \
                    && matching_dirs+=("$candidate")
            done
            if [[ "${#matching_dirs[@]}" == 1 ]]; then
                recovery_dir="${matching_dirs[0]}"
            elif [[ "${#matching_dirs[@]}" == 0 \
                && "$prefix" =~ ^osac(5530|6752)-[0-9]{14}$ ]]; then
                recovery_dir=""
            else
                die "Could not identify unique recovery data for Step 5 client ${container}"
            fi
        fi
        previous_prefix="$DHCP_CLIENT_PREFIX"
        DHCP_CLIENT_PREFIX="$prefix"
        stop_dhcp_client "$client"
        docker exec "$container" ip address flush dev eth0 >/dev/null 2>&1 || true
        docker exec "$container" ip route flush dev eth0 >/dev/null 2>&1 || true

        if [[ -n "$recovery_dir" ]]; then
            [[ "$recovery_dir" != "$TEMP_DIR" \
                && -f "$recovery_dir/client-${client}.mac" ]] \
                || die "Step 5 client ${container} has no saved MAC recovery data"
            duplicate=false
            for candidate in "${STALE_RECOVERY_DIRS[@]}"; do
                [[ "$candidate" == "$recovery_dir" ]] && duplicate=true
            done
            [[ "$duplicate" == true ]] || STALE_RECOVERY_DIRS+=("$recovery_dir")
            saved_mac="$(tr '[:upper:]' '[:lower:]' \
                <"$recovery_dir/client-${client}.mac" | tr -d '\r\n')"
            [[ "$saved_mac" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] \
                || die "Saved MAC for Step 5 client ${container} is invalid"
            attachment_file="$recovery_dir/${client}-apply-network-attachment.json"
            if [[ ! -f "$attachment_file" ]]; then
                attachment_file="$recovery_dir/${client}-delete-network-attachment.json"
            fi
        else
            client_link "$client"
            switch_vlan_json="$(switch_exec "$CLIENT_SWITCH" bridge -j vlan show dev "$CLIENT_SWITCH_PORT")" \
                || die "Could not verify the legacy Step 5 client ${container} switch port"
            provisioning_vlan="$(cleanup_provisioning_vlan)" \
                || die "Could not read the declared AgentlessNet provisioning VLAN"
            jq -e --arg port "$CLIENT_SWITCH_PORT" --argjson vlan "$provisioning_vlan" '
              length == 1
              and .[0].ifname == $port
              and (.[0].vlans | length == 1)
              and (.[0].vlans[0].vlan | tonumber) == $vlan
              and (.[0].vlans[0].flags | index("PVID") != null)
              and (.[0].vlans[0].flags | index("Egress Untagged") != null)
            ' <<<"$switch_vlan_json" >/dev/null \
                || die "Legacy Step 5 client ${container} is not on the provisioning access VLAN"
            info "Legacy Step 5 client ${container} is on the provisioning VLAN; removing its stale container and link."
            attachment_file=""
        fi

        if [[ -n "$attachment_file" && -f "$attachment_file" ]]; then
            resource_json="$(jq -ce '.osac_job_vars' "$attachment_file")" \
                || die "Saved NetworkAttachment recovery input for ${container} is invalid"
            jq -e --arg client "$client" '
              (.task == "apply_network_attachment" or .task == "delete_network_attachment")
              and .manager.name == "agentless_net" and .manager.type == "fabric"
              and .resource.apiVersion == "osac.openshift.io/v1alpha1"
              and .resource.kind == "NetworkAttachment"
              and .resource.metadata.name == ("baremetalinstance-" + .target.id)
              and .resource.id == .target.id
              and .target.kind == "BareMetalInstance"
              and .target.host_name == ("osac-e2e-" + $client)
              and (.resource.metadata.uid | type == "string" and test("^[0-9a-f-]{36}$"))
              and .network_attachment.interface.type == "physical"
              and .network_attachment.interface.name == "eth0"
              and (.network_attachment.interface.mac_address | type == "string" and test("^([0-9a-f]{2}:){5}[0-9a-f]{2}$"))
            ' <<<"$resource_json" >/dev/null \
                || die "Saved NetworkAttachment identity for Step 5 client ${container} is outside the E2E scope"
            api_id="$(jq -er '.target.id' <<<"$resource_json")"
            attachment_uid="$(jq -er '.resource.metadata.uid' <<<"$resource_json")"
            subnet_ref="$(jq -er '.network_attachment.subnet' <<<"$resource_json")"
            selected_subnet=false
            for candidate_subnet in "${CREATED_SUBNET_IDS[@]}"; do
                if [[ "$candidate_subnet" == "$subnet_ref" ]]; then
                    selected_subnet=true
                    break
                fi
            done
            [[ "$selected_subnet" == true ]] \
                || die "Step 5 client ${container} references a Subnet outside the selected cleanup scope"

            CLIENT_BMI_API_ID["$client"]="$api_id"
            CLIENT_ATTACHMENT_UID["$client"]="$attachment_uid"
            CLIENT_ATTACHMENT_SUBNET["$client"]="$subnet_ref"
            CLIENT_ATTACHMENT_ACTIVE["$client"]=true
            CLIENT_ATTACHMENT_PENDING["$client"]=false
            CLIENT_PRESERVED_MAC["$client"]="$saved_mac"
            offboard_client_from_subnet "$client" "$subnet_ref" \
                || die "Could not remove Step 5 client ${container} through delete_network_attachment"
        fi

        docker rm -f "$container" >/dev/null \
            || die "Could not remove Step 5 DHCP client container ${container}"
        link="$(client_macvlan_name "$client")"
        if sudo ip link show dev "$link" >/dev/null 2>&1; then
            sudo ip link delete dev "$link" \
                || die "Could not remove Step 5 DHCP client link ${link}"
        fi
        DHCP_CLIENT_PREFIX="$previous_prefix"
    done

    CLEANUP_CLIENTS_COMPLETE=true
    info "Removed interrupted Step 5 DHCP client containers and links."
}

prepare_suite_cleanup() {
    local vn_filter subnet_filter eip_filter vn_items subnet_items eip_items
    local bmi_filter bmi_items attachment_filter attachment_items attachment_object attachment_id attachment_cr attachment_uid
    local nat_gateway_filter nat_gateway_items nat_gateway_object nat_gateway_cr nat_gateway_crs nat_gateway_uid nat_gateway_vn_id nat_gateway_vn_uid nat_gateway_vn_cr nat_gateway_eip_id nat_gateway_eip_uid nat_gateway_eip_cr nat_gateway_id
    local pool_request pool_response pool_error pool_items external_ips state_before=""
    local pool_object pool_id pool_name pool_cidr pool_crs pool_count pool_cr pool_uid
    local pool_state pool_status allocated available total active_count pool_initial_entry
    local eip_object eip_id eip_name eip_cr eip_uid eip_pool eip_address id item attachment_eip_id attachment_bmi_id
    local eip_candidate selected_eip
    local pool_ip_crs pool_ip_count pool_eip_ids_json selected_parent parent_id_candidate
    local provider_ip_rows provider_ip_count assigned_id
    local vn_ids_json subnet_ids_json pool_uids_json pool_ids_json eip_uids_json eip_ids_json attachment_uids_json attachment_ids_json
    local nat_gateway_uids_json nat_gateway_ids_json selected_nat_gateway_ids_json nat_gateway_orphan_rows
    local snapshot synthetic_row synthetic_id synthetic_uid synthetic_eip_id synthetic_address
    local -a vn_ids=() vn_uids=() subnet_ids=() subnet_uids=()
    local -a pool_ids=() pool_uids=() pool_cidrs=() pool_eip_ids_jsons=() pool_initial_entries=()
    local -a pool_initial_allocated=() pool_initial_available=()
    local -a eip_ids=() eip_uids=() assigned_eip_ids=()
    local -a bmi_ids=() bmi_uids=() attachment_ids=() attachment_uids=()
    local -a synthetic_attachment_ids=() synthetic_attachment_uids=()
    local -a nat_gateway_ids=() nat_gateway_uids=() nat_gateway_vn_ids=() nat_gateway_eip_ids=()
    local -a pool_eip_ids=() pool_eip_uids=()
    local index

    vn_filter="$(cleanup_name_filter 'agentless-smoke-vn-' "$VIRTUAL_NETWORK_NAME_INPUT")"
    subnet_filter="$vn_filter"
    if [[ "$SUITE_USES_VN" == true ]]; then
        vn_items="$(cleanup_cli_list_json virtualnetwork "$vn_filter")" \
            || die "Could not list test VirtualNetworks for cleanup"
        jq -e --arg tenant "$OSAC_TENANT" --arg prefix 'agentless-smoke-vn-' \
            --arg custom "$VIRTUAL_NETWORK_NAME_INPUT" '
          all(.[]; .metadata.tenant == $tenant
            and (.metadata.name | (startswith($prefix) or ($custom != "" and startswith($custom))))
            and (.id | type == "string" and test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")))' \
            <<<"$vn_items" >/dev/null \
            || die "Fulfillment returned a VirtualNetwork outside the test tenant or name scope"
        while IFS= read -r id; do
            [[ -n "$id" ]] || continue
            local cr uid
            cr="$(virtual_network_cr_json "$id")"
            jq -e '.status.networkManagers.fabric.name == "agentless_net"' \
                <<<"$cr" >/dev/null \
                || die "Refusing to clean a test-named VirtualNetwork managed by another provider"
            uid="$id"
            vn_ids+=("$id")
            vn_uids+=("$uid")
        done < <(jq -r '.[].id' <<<"$vn_items")
    fi

    if [[ "$SUITE_USES_SUBNET" == true || "$SUITE_USES_VN" == true ]]; then
        subnet_items="$(cleanup_cli_list_json subnet "$subnet_filter")" \
            || die "Could not list test Subnets for cleanup"
        jq -e --arg tenant "$OSAC_TENANT" --arg prefix 'agentless-smoke-vn-' \
            --arg custom "$VIRTUAL_NETWORK_NAME_INPUT" '
          all(.[]; .metadata.tenant == $tenant
            and (.metadata.name | (startswith($prefix) or ($custom != "" and startswith($custom))))
            and (.id | type == "string" and test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")))' \
            <<<"$subnet_items" >/dev/null \
            || die "Fulfillment returned a Subnet outside the test tenant or name scope"
        if [[ "$SUITE_USES_SUBNET" != true ]] \
            && [[ "$(jq -er 'length' <<<"$subnet_items")" != 0 ]]; then
            die "Test Subnets remain; use --cleanup --subnet-dhcp or --cleanup --full before deleting VirtualNetworks"
        fi
        if [[ "$SUITE_USES_SUBNET" == true ]]; then
            while IFS= read -r item; do
                [[ -n "$item" ]] || continue
                local parent_id cr uid
                id="$(jq -er '.id' <<<"$item")"
                parent_id="$(cleanup_subnet_parent_id "$item")" \
                    || die "Test Subnet ${id} has no parent VirtualNetwork reference"
                selected_parent=false
                for parent_id_candidate in "${vn_ids[@]}"; do
                    if [[ "$parent_id_candidate" == "$parent_id" ]]; then
                        selected_parent=true
                        break
                    fi
                done
                [[ "$selected_parent" == true ]] \
                    || die "Subnet ${id} is not attached to a selected E2E VirtualNetwork"
                cr="$(subnet_cr_json "$id" "$parent_id")"
                jq -e '.status.networkManagers.fabric.name == "agentless_net"' \
                    <<<"$cr" >/dev/null \
                    || die "Refusing to clean a test-named Subnet managed by another provider"
                uid="$id"
                subnet_ids+=("$id")
                subnet_uids+=("$uid")
            done < <(jq -c '.[]' <<<"$subnet_items")
        fi
    fi

    eip_items='[]'
    if [[ "$SUITE_USES_EXTERNAL_IP" == true ]]; then
        eip_filter='this.metadata.name.startsWith("agentless-eip-")'
        eip_items="$(cleanup_cli_list_json externalip "$eip_filter")" \
            || die "Could not list test ExternalIPs for cleanup"
        jq -e --arg tenant "$OSAC_TENANT" '
          all(.[]; .metadata.tenant == $tenant
            and (.metadata.name | startswith("agentless-eip-"))
            and (.id | type == "string" and test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")))' \
            <<<"$eip_items" >/dev/null \
            || die "Fulfillment returned an ExternalIP outside the test tenant or name scope"
    fi

    bmi_items='[]'
    attachment_items='[]'
    if [[ "$SUITE_USES_EXTERNAL_IP_ATTACHMENT" == true ]]; then
        attachment_filter='this.metadata.name.startsWith("agentless-eip-attach-")'
        attachment_items="$(cleanup_cli_list_json externalipattachment "$attachment_filter")" \
            || die "Could not list test ExternalIPAttachments for cleanup"
        jq -e --arg tenant "$OSAC_TENANT" '
          all(.[]; .metadata.tenant == $tenant
            and (.metadata.name | startswith("agentless-eip-attach-"))
            and (.id | type == "string" and test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")))' \
            <<<"$attachment_items" >/dev/null \
            || die "Fulfillment returned an ExternalIPAttachment outside the E2E tenant or name scope"
        if [[ "$(jq -er 'length' <<<"$attachment_items")" -gt 0 ]]; then
            bmi_filter='this.metadata.name.startsWith("agentless-eip-bmi-")'
            bmi_items="$(cleanup_cli_list_json baremetalinstance "$bmi_filter")" \
                || die "Could not list legacy BMaaS targets for attachment cleanup"
            jq -e --arg tenant "$OSAC_TENANT" '
              all(.[]; .metadata.tenant == $tenant
                and (.metadata.name | startswith("agentless-eip-bmi-"))
                and (.id | type == "string" and test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")))' \
                <<<"$bmi_items" >/dev/null \
                || die "Fulfillment returned a legacy BMI outside the E2E tenant or name scope"
            while IFS= read -r id; do
                [[ -n "$id" ]] || continue
                local bmi_cr bmi_uid
                bmi_cr="$(baremetal_instance_cr_json "$id")" \
                    || die "Legacy test target ${id} has no unique Kubernetes CR"
                bmi_uid="$id"
                bmi_ids+=("$id")
                bmi_uids+=("$bmi_uid")
            done < <(jq -r '.[].id' <<<"$bmi_items")
        fi
        while IFS= read -r attachment_id; do
            [[ -n "$attachment_id" ]] || continue
            attachment_cr="$(external_ip_attachment_cr_json "$attachment_id")" \
                || die "Test ExternalIPAttachment ${attachment_id} has no unique Kubernetes CR"
            attachment_uid="$attachment_id"
            attachment_eip_id="$(jq -er '.spec.externalIP' <<<"$attachment_cr")" \
                || die "Test ExternalIPAttachment ${attachment_id} has no ExternalIP reference"
            attachment_bmi_id="$(jq -er '.spec.baremetalInstance' <<<"$attachment_cr")" \
                || die "Test ExternalIPAttachment ${attachment_id} has no BMI reference"
            local selected_eip=false
            while IFS= read -r eip_id; do
                if [[ "$eip_id" == "$attachment_eip_id" ]]; then
                    selected_eip=true
                    break
                fi
            done < <(jq -r '.[].id' <<<"$eip_items")
            [[ "$selected_eip" == true ]] \
                || die "ExternalIPAttachment ${attachment_id} references an ExternalIP outside the test name scope"
            [[ " ${bmi_ids[*]} " == *" ${attachment_bmi_id} "* ]] \
                || die "ExternalIPAttachment ${attachment_id} references a BMI outside the test name scope"
            attachment_ids+=("$attachment_id")
            attachment_uids+=("$attachment_uid")
        done < <(jq -r '.[].id' <<<"$attachment_items")
    fi

    nat_gateway_items='[]'
    if [[ "$SUITE_USES_NAT_GATEWAY" == true ]]; then
        nat_gateway_filter='this.metadata.name.startsWith("agentless-natgw-")'
        nat_gateway_items="$(cleanup_cli_list_json natgateway "$nat_gateway_filter")" \
            || die "Could not list test NATGateways for cleanup"
        jq -e --arg tenant "$OSAC_TENANT" '
          all(.[]; .metadata.tenant == $tenant
            and (.metadata.name | startswith("agentless-natgw-"))
            and (.id | type == "string" and test("^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")))' \
            <<<"$nat_gateway_items" >/dev/null \
            || die "Fulfillment returned a NATGateway outside the test tenant or name scope"
        if [[ "$(jq -er 'length' <<<"$nat_gateway_items")" -gt 0 ]]; then
            state_before="$(state_snapshot)" \
                || die "Could not read AgentlessNet state before NATGateway cleanup discovery"
        fi
        while IFS= read -r nat_gateway_object; do
            [[ -n "$nat_gateway_object" ]] || continue
            nat_gateway_id="$(jq -er '.id' <<<"$nat_gateway_object")"
            nat_gateway_crs="$(nat_gateway_crs_json "$nat_gateway_id")" \
                || die "Could not find NATGateway CR ${nat_gateway_id} during cleanup discovery"
            [[ "$(jq -er '.items | length' <<<"$nat_gateway_crs")" == 1 ]] \
                || die "NATGateway ${nat_gateway_id} has no unique Kubernetes CR"
            nat_gateway_cr="$(jq -c '.items[0]' <<<"$nat_gateway_crs")"
            nat_gateway_vn_id="$(jq -er '.spec.virtualNetwork' <<<"$nat_gateway_cr")" \
                || die "NATGateway ${nat_gateway_id} has no VirtualNetwork reference"
            nat_gateway_eip_id="$(jq -er '.spec.externalIP' <<<"$nat_gateway_cr")" \
                || die "NATGateway ${nat_gateway_id} has no ExternalIP reference"
            nat_gateway_cr="$(nat_gateway_cr_json "$nat_gateway_id" \
                "$nat_gateway_vn_id" "$nat_gateway_eip_id")" \
                || die "NATGateway ${nat_gateway_id} identity is outside cleanup scope"
            selected_parent=false
            for parent_id_candidate in "${vn_ids[@]}"; do
                [[ "$parent_id_candidate" == "$nat_gateway_vn_id" ]] && selected_parent=true
            done
            [[ "$selected_parent" == true ]] \
                || die "NATGateway ${nat_gateway_id} references a VirtualNetwork outside cleanup scope"
            selected_eip=false
            while IFS= read -r eip_candidate; do
                if [[ "$eip_candidate" == "$nat_gateway_eip_id" ]]; then
                    selected_eip=true
                    break
                fi
            done < <(jq -r '.[].id' <<<"$eip_items")
            [[ "$selected_eip" == true ]] \
                || die "NATGateway ${nat_gateway_id} references an ExternalIP outside cleanup scope"
            nat_gateway_eip_cr="$(external_ip_cr_json "$nat_gateway_eip_id" "")" \
                || die "NATGateway ${nat_gateway_id} ExternalIP CR is unavailable"
            pool_id="$(jq -er '.spec.pool' <<<"$nat_gateway_eip_cr")" \
                || die "NATGateway ${nat_gateway_id} ExternalIP has no pool reference"
            EXTERNAL_IP_POOL_ID="$pool_id"
            pool_status="$(external_ip_pool_get_json)" \
                || die "Could not inspect the test pool for NATGateway ${nat_gateway_id}"
            jq -e --arg id "$pool_id" '
              .object.id == $id
              and .object.metadata.tenant == "shared"
              and (.object.metadata.name | startswith("agentless-e2e-pool-"))
              and (.object.spec.ipFamily == "IP_FAMILY_IPV4" or .object.spec.ipFamily == "IPv4")
              and (.object.spec.cidrs | type == "array" and length == 1)' \
                <<<"$pool_status" >/dev/null \
                || die "NATGateway ${nat_gateway_id} ExternalIP references a pool outside cleanup scope"
            EXTERNAL_IP_POOL_CIDR="$(jq -er '.object.spec.cidrs[0]' <<<"$pool_status")" \
                || die "Test pool ${pool_id} has no unique IPv4 CIDR"
            pool_crs="$(external_ip_pool_crs_json "$pool_id")" \
                || die "Could not inspect the Kubernetes pool for NATGateway ${nat_gateway_id}"
            [[ "$(jq -er '.items | length' <<<"$pool_crs")" == 1 ]] \
                || die "Test pool ${pool_id} has no unique Kubernetes CR"
            pool_cr="$(jq -c '.items[0]' <<<"$pool_crs")"
            external_ip_pool_validate_cr_identity "$pool_cr" "$pool_id" \
                || die "Test pool ${pool_id} Kubernetes CR identity does not match Fulfillment"
            nat_gateway_uid="$nat_gateway_id"
            nat_gateway_vn_cr="$(virtual_network_cr_json "$nat_gateway_vn_id")" \
                || die "NATGateway ${nat_gateway_id} VirtualNetwork CR is unavailable"
            nat_gateway_vn_uid="$nat_gateway_vn_id"
            nat_gateway_eip_cr="$(external_ip_cr_json "$nat_gateway_eip_id" "$pool_id")" \
                || die "NATGateway ${nat_gateway_id} ExternalIP CR is unavailable"
            nat_gateway_eip_uid="$nat_gateway_eip_id"
            local provider_rows provider_count
            provider_rows="$(jq -ce --arg uid "$nat_gateway_uid" \
                '[.nat_gateways[] | select(.uid == $uid)]' <<<"$state_before")" \
                || die "Could not inspect saved NATGateway provider state"
            provider_count="$(jq -er 'length' <<<"$provider_rows")"
            [[ "$provider_count" -le 1 ]] \
                || die "NATGateway ${nat_gateway_id} has duplicate provider rows"
            if [[ "$provider_count" == 1 ]]; then
                jq -e --arg id "$nat_gateway_id" --arg uid "$nat_gateway_uid" \
                    --arg vn_uid "$nat_gateway_vn_uid" --arg eip_uid "$nat_gateway_eip_uid" \
                    --arg tenant "$OSAC_TENANT" '
                  .[0].uid == $uid
                  and .[0].fulfillment_id == $id
                  and .[0].tenant_id == $tenant
                  and .[0].virtual_network_uid == $vn_uid
                  and .[0].external_ip_uid == $eip_uid' <<<"$provider_rows" >/dev/null \
                    || die "NATGateway ${nat_gateway_id} saved provider identity is outside cleanup scope"
            fi
            nat_gateway_ids+=("$nat_gateway_id")
            nat_gateway_uids+=("$nat_gateway_uid")
            nat_gateway_vn_ids+=("$nat_gateway_vn_id")
            nat_gateway_eip_ids+=("$nat_gateway_eip_id")
        done < <(jq -c '.[]' <<<"$nat_gateway_items")
    fi

    pool_items='[]'
    external_ips='{"items":[]}'
    if [[ "$SUITE_USES_POOL" == true ]]; then
        pool_request="${TEMP_DIR}/cleanup-external-ip-pools.request.json"
        pool_response="${TEMP_DIR}/cleanup-external-ip-pools.response.json"
        pool_error="${TEMP_DIR}/cleanup-external-ip-pools.error.json"
        jq -n '{filter:"this.metadata.tenant == \"shared\""}' >"$pool_request" \
            || die "Could not write ExternalIPPool cleanup lookup request"
        if ! external_ip_pool_rpc List "$pool_request" "$pool_response" "$pool_error"; then
            cat "$pool_error" >&2
            die "Could not list shared ExternalIPPools for cleanup"
        fi
        pool_items="$(external_ip_pool_list_items "$pool_response")" \
            || die "Private Fulfillment List returned an invalid ExternalIPPool response"
        pool_items="$(jq -ce '[.[] | select((.metadata.name // "") | startswith("agentless-e2e-pool-"))]' \
            <<<"$pool_items")" \
            || die "Could not select test ExternalIPPools for cleanup"
        if [[ "$(jq -er 'length' <<<"$pool_items")" != 0 ]]; then
            external_ips="$(oc get externalips -n "$NETWORKING_NAMESPACE" -o json)" \
                || die "Could not list ExternalIP CRs before pool cleanup"
            state_before="$(state_snapshot)" \
                || die "Could not read AgentlessNet state before suite cleanup"
        fi

        while IFS= read -r pool_object; do
            [[ -n "$pool_object" ]] || continue
            pool_id="$(jq -er '.id' <<<"$pool_object")" \
                || die "Test ExternalIPPool has no Fulfillment UUID"
            pool_name="$(jq -er '.metadata.name' <<<"$pool_object")"
            pool_cidr="$(jq -er '.spec.cidrs | select(type == "array" and length == 1) | .[0]' <<<"$pool_object")" \
                || die "Test ExternalIPPool ${pool_name} has an invalid CIDR list"
            jq -e --arg name "$pool_name" --arg id "$pool_id" '
              .metadata.tenant == "shared"
              and (.metadata.name | startswith("agentless-e2e-pool-"))
              and .id == $id
              and (.spec.ipFamily == "IP_FAMILY_IPV4" or .spec.ipFamily == "IPv4")' \
                <<<"$pool_object" >/dev/null \
                || die "Refusing to clean an ExternalIPPool outside the E2E name and tenant scope"

            EXTERNAL_IP_POOL_ID="$pool_id"
            EXTERNAL_IP_POOL_CIDR="$pool_cidr"
            pool_crs="$(external_ip_pool_crs_json "$pool_id")" \
                || die "Could not inspect test ExternalIPPool ${pool_id} in Kubernetes"
            pool_count="$(jq -er '.items | length' <<<"$pool_crs")" \
                || die "Could not count ExternalIPPool CRs for cleanup"
            [[ "$pool_count" -le 1 ]] \
                || die "Multiple Kubernetes ExternalIPPool CRs found for ${pool_id}"
            if [[ "$pool_count" == 1 ]]; then
                pool_cr="$(jq -c '.items[0]' <<<"$pool_crs")"
                external_ip_pool_validate_cr_identity "$pool_cr" "$pool_id" \
                    || die "ExternalIPPool ${pool_id} CR identity does not match its Fulfillment object"
                pool_uid="$pool_id"
            else
                pool_uid="$(jq -r --arg id "$pool_id" \
                    '[.external_ip_pools[] | select(.fulfillment_id == $id) | .uid] | first // ""' \
                    <<<"$state_before")"
            fi
            pool_initial_entry="$(jq -ce --arg id "$pool_id" \
                '[.external_ip_pools[] | select(.fulfillment_id == $id)]
                 | if length == 1 then .[0] else error("expected one API-ID pool state row") end' \
                <<<"$state_before")" \
                || die "ExternalIPPool $pool_id has no API-ID state snapshot"

            pool_eip_ids=()
            pool_eip_uids=()
            if [[ "$SUITE_USES_EXTERNAL_IP" == true ]]; then
                while IFS= read -r eip_object; do
                    [[ -n "$eip_object" ]] || continue
                    eip_id="$(jq -er '.id' <<<"$eip_object")"
                    eip_name="$(jq -er '.metadata.name' <<<"$eip_object")"
                    eip_cr="$(jq -ce --arg id "$eip_id" \
                        '[.items[] | select(.metadata.labels["osac.openshift.io/externalip-uuid"] == $id)]
                         | if length == 1 then .[0] else error("expected one ExternalIP CR") end' \
                        <<<"$external_ips")" \
                        || die "ExternalIP ${eip_id} has no unique Kubernetes CR"
                    eip_pool="$(jq -er '.spec.pool' <<<"$eip_cr")" \
                        || die "ExternalIP ${eip_id} has no pool reference"
                    if [[ "$eip_pool" == "$pool_id" ]]; then
                        [[ "$(jq -r '.metadata.annotations["osac.openshift.io/tenant"] // ""' <<<"$eip_cr")" == "$OSAC_TENANT" ]] \
                            || die "ExternalIP ${eip_id} belongs to a different tenant"
                        [[ "$(jq -r '.status.networkManagers.fabric.name // ""' <<<"$eip_cr")" == agentless_net ]] \
                            || die "ExternalIP ${eip_id} is not assigned to AgentlessNet"
                        eip_uid="$eip_id"
                        eip_address="$(jq -r '.status.address // ""' <<<"$eip_cr")"
                        [[ -n "$eip_address" ]] \
                            || die "ExternalIP ${eip_id} has no address for route cleanup"
                        pool_eip_ids+=("$eip_id")
                        pool_eip_uids+=("$eip_uid")
                        CLEANUP_EIP_ADDRESSES+=("$eip_address")
                    fi
                done < <(jq -c '.[]' <<<"$eip_items")
            fi

            pool_ip_crs="$(jq -ce --arg id "$pool_id" \
                '[.items[] | select(.spec.pool == $id)]' <<<"$external_ips")" \
                || die "Could not select ExternalIP CRs for pool ${pool_id}"
            pool_ip_count="$(jq -er 'length' <<<"$pool_ip_crs")"
            if [[ "$SUITE_USES_EXTERNAL_IP" != true && "$pool_ip_count" != 0 ]]; then
                die "ExternalIPPool ${pool_name} still has ExternalIPs; use --cleanup --external-ip or --cleanup --full"
            fi
            if [[ "$pool_ip_count" != "${#pool_eip_ids[@]}" ]]; then
                die "ExternalIPPool ${pool_name} has ExternalIPs outside the selected E2E name scope"
            fi
            pool_eip_ids_json="$(cleanup_array_json "${pool_eip_ids[@]}")"
            provider_ip_rows="$(jq -ce --arg uid "$pool_uid" \
                '[.external_ips[] | select(.pool_uid == $uid)]' <<<"$state_before")" \
                || die "Could not inspect provider ExternalIP state for pool ${pool_id}"
            provider_ip_count="$(jq -er 'length' <<<"$provider_ip_rows")"
            [[ "$provider_ip_count" == "${#pool_eip_ids[@]}" ]] \
                || die "ExternalIPPool ${pool_name} has provider allocations outside the selected E2E resources"
            if [[ "$provider_ip_count" -gt 0 ]]; then
                jq -e --argjson ids "$pool_eip_ids_json" \
                    'all(.[]; .fulfillment_id as $id | ($ids | index($id)) != null)' \
                    <<<"$provider_ip_rows" >/dev/null \
                    || die "ExternalIPPool ${pool_name} has a provider reservation outside the E2E name scope"
            fi

            EXTERNAL_IP_POOL_API_ID="$pool_uid"
            pool_status="$(external_ip_pool_get_json)" \
                || die "Could not read ExternalIPPool ${pool_id} counters before cleanup"
            allocated="$(jq -er '(.object.status.allocated // 0) | tonumber' <<<"$pool_status")" \
                || die "ExternalIPPool ${pool_id} has an invalid allocated counter"
            available="$(jq -er '(.object.status.available // 0) | tonumber' <<<"$pool_status")" \
                || die "ExternalIPPool ${pool_id} has an invalid available counter"
            total="$(jq -er '.object.status.total | tonumber' <<<"$pool_status")" \
                || die "ExternalIPPool ${pool_id} has an invalid total counter"
            [[ "$allocated" == "$provider_ip_count" && "$available" -le "$total" ]] \
                || die "ExternalIPPool ${pool_name} counters do not match its E2E provider allocations"
            pool_ids+=("$pool_id")
            pool_uids+=("$pool_uid")
            pool_cidrs+=("$pool_cidr")
            pool_initial_entries+=("$pool_initial_entry")
            pool_eip_ids_jsons+=("$pool_eip_ids_json")
            pool_initial_allocated+=("$((allocated - provider_ip_count))")
            pool_initial_available+=("$((available + provider_ip_count))")
            eip_ids+=("${pool_eip_ids[@]}")
            eip_uids+=("${pool_eip_uids[@]}")
            assigned_eip_ids+=("${pool_eip_ids[@]}")
        done < <(jq -c '.[]' <<<"$pool_items")

        if [[ "$SUITE_USES_EXTERNAL_IP" == true ]]; then
            for eip_id in $(jq -r '.[].id' <<<"$eip_items"); do
                local assigned=false
                for assigned_id in "${assigned_eip_ids[@]}"; do
                    [[ "$assigned_id" == "$eip_id" ]] && assigned=true
                done
                [[ "$assigned" == true ]] \
                    || die "Test ExternalIP ${eip_id} does not belong to a selected E2E ExternalIPPool"
            done
        fi
    fi

    if [[ "$SUITE_USES_NAT_GATEWAY" == true ]]; then
        for nat_gateway_eip_id in "${nat_gateway_eip_ids[@]}"; do
            local selected_nat_gateway_eip=false
            for eip_id in "${eip_ids[@]}"; do
                [[ "$eip_id" == "$nat_gateway_eip_id" ]] && selected_nat_gateway_eip=true
            done
            [[ "$selected_nat_gateway_eip" == true ]] \
                || die "Test NATGateway references an ExternalIP outside the selected E2E pool"
        done
    fi

    if [[ -z "$state_before" ]]; then
        state_before="$(state_snapshot)" \
            || die "Could not snapshot AgentlessNet state before suite cleanup"
    fi
    if [[ "$SUITE_USES_NAT_GATEWAY" == true ]]; then
        selected_nat_gateway_ids_json="$(cleanup_array_json "${nat_gateway_ids[@]}")"
        nat_gateway_orphan_rows="$(jq -ce --arg tenant "$OSAC_TENANT" \
            --arg custom_vn "$VIRTUAL_NETWORK_NAME_INPUT" \
            --argjson ids "$selected_nat_gateway_ids_json" '
          [.nat_gateways[]
            | select(.tenant_id == $tenant
              and ((.payload.context.external_ip.name // "") | startswith("agentless-eip-"))
              and (((.payload.context.virtual_network.name // "") | startswith("agentless-smoke-vn-"))
                or ($custom_vn != "" and
                  ((.payload.context.virtual_network.name // "") | startswith($custom_vn)))))
            | select((.fulfillment_id as $id | ($ids | index($id))) == null)]' \
            <<<"$state_before")" \
            || die "Could not check for orphaned test NATGateway provider rows"
        [[ "$(jq -er 'length' <<<"$nat_gateway_orphan_rows")" == 0 ]] \
            || die "Found a test NATGateway provider row without a matching test CR; preserving state for manual recovery"
    fi
    if [[ "$SUITE_USES_EXTERNAL_IP_ATTACHMENT" == true ]]; then
        while IFS= read -r synthetic_row; do
            [[ -n "$synthetic_row" ]] || continue
            jq -e --arg tenant "$OSAC_TENANT" \
                --argjson vns "$(cleanup_array_json "${vn_ids[@]}")" \
                --argjson subnets "$(cleanup_array_json "${subnet_ids[@]}")" \
                --argjson eips "$(jq -c '[.[].id]' <<<"$eip_items")" '
              .tenant_id == $tenant
              and (.virtual_network_uid as $id | ($vns | index($id)) != null)
              and (.subnet_uid as $id | ($subnets | index($id)) != null)
              and (.external_ip_uid as $id | ($eips | index($id)) != null)
              and .payload.context.destination.routing_domain.type == "tenant_virtual_network"
            ' <<<"$synthetic_row" >/dev/null \
                || die "Synthetic ExternalIPAttachment provider state is outside the cleanup scope"
            synthetic_id="$(jq -er '.fulfillment_id' <<<"$synthetic_row")" \
                || die "Synthetic ExternalIPAttachment state has no Fulfillment UUID"
            synthetic_uid="$(jq -er '.uid' <<<"$synthetic_row")" \
                || die "Synthetic ExternalIPAttachment state has no API ID"
            synthetic_eip_id="$(jq -er '.payload.context.external_ip.id' <<<"$synthetic_row")" \
                || die "Synthetic ExternalIPAttachment state has no ExternalIP UUID"
            synthetic_address="$(jq -er '.external_address' <<<"$synthetic_row")" \
                || die "Synthetic ExternalIPAttachment state has no allocated address"
            [[ "$synthetic_id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ \
                && "$synthetic_uid" =~ ^[0-9a-f-]{36}$ ]] \
                || die "Synthetic ExternalIPAttachment state has an invalid identity"
            local selected_synthetic_eip=false selected_test_eip
            for selected_test_eip in "${eip_ids[@]}"; do
                [[ "$selected_test_eip" == "$synthetic_eip_id" ]] \
                    && selected_synthetic_eip=true
            done
            [[ "$selected_synthetic_eip" == true ]] \
                || die "Synthetic ExternalIPAttachment ${synthetic_id} references an ExternalIP outside cleanup scope"
            synthetic_attachment_ids+=("$synthetic_id")
            synthetic_attachment_uids+=("$synthetic_uid")
            CLEANUP_EIP_ADDRESSES+=("$synthetic_address")
        done < <(jq -ce --arg tenant "$OSAC_TENANT" \
            --argjson vns "$(cleanup_array_json "${vn_ids[@]}")" \
            --argjson subnets "$(cleanup_array_json "${subnet_ids[@]}")" \
            --argjson eips "$(jq -c '[.[].id]' <<<"$eip_items")" '
          [.external_ip_attachments[] | . as $entry
            | select($entry.tenant_id == $tenant
              and ($vns | index($entry.virtual_network_uid)) != null
              and ($subnets | index($entry.subnet_uid)) != null
              and ($eips | index($entry.external_ip_uid)) != null)][]
        ' <<<"$state_before")
    fi
    printf '%s\n' "$state_before" >"$CURRENT_STATE_FILE" \
        || die "Could not save the cleanup baseline state"
    CLEANUP_STATE_FILE="${TEMP_DIR}/cleanup-state.json"
    cp -- "$CURRENT_STATE_FILE" "$CLEANUP_STATE_FILE" \
        || die "Could not preserve the pre-cleanup provider snapshot"

    CLEANUP_VN_UIDS=("${vn_uids[@]}")
    CLEANUP_SUBNET_UIDS=("${subnet_uids[@]}")
    CLEANUP_POOL_UIDS=("${pool_uids[@]}")
    CLEANUP_POOL_IDS=("${pool_ids[@]}")
    CLEANUP_POOL_CIDRS=("${pool_cidrs[@]}")
    CLEANUP_POOL_EIP_IDS_JSON=("${pool_eip_ids_jsons[@]}")
    CLEANUP_POOL_INITIAL_ENTRIES=("${pool_initial_entries[@]}")
    CLEANUP_EIP_UIDS=("${eip_uids[@]}")
    CLEANUP_EIP_IDS=("${eip_ids[@]}")
    CLEANUP_ATTACHMENT_UIDS=("${attachment_uids[@]}" "${synthetic_attachment_uids[@]}")
    CLEANUP_ATTACHMENT_IDS=("${attachment_ids[@]}" "${synthetic_attachment_ids[@]}")
    CLEANUP_NAT_GATEWAY_UIDS=("${nat_gateway_uids[@]}")
    CLEANUP_NAT_GATEWAY_IDS=("${nat_gateway_ids[@]}")
    CLEANUP_SYNTHETIC_ATTACHMENT_UIDS=("${synthetic_attachment_uids[@]}")
    CLEANUP_SYNTHETIC_ATTACHMENT_IDS=("${synthetic_attachment_ids[@]}")
    CLEANUP_BMI_IDS=("${bmi_ids[@]}")
    CLEANUP_BMI_UIDS=("${bmi_uids[@]}")
    CLEANUP_PENDING_POOL_IDS=("${pool_ids[@]}")
    CREATED_IDS=("${vn_ids[@]}")
    CREATED_SUBNET_IDS=("${subnet_ids[@]}")
    CREATED_EXTERNAL_IP_IDS=("${eip_ids[@]}")
    CREATED_EXTERNAL_IP_ATTACHMENT_IDS=("${attachment_ids[@]}")
    CREATED_NAT_GATEWAY_IDS=("${nat_gateway_ids[@]}")
    CREATED_NAT_GATEWAY_UIDS=("${nat_gateway_uids[@]}")
    CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_IDS=("${synthetic_attachment_ids[@]}")
    CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_UIDS=("${synthetic_attachment_uids[@]}")
    CREATED_BARE_METAL_INSTANCE_IDS=("${bmi_ids[@]}")

    vn_ids_json="$(cleanup_array_json "${CLEANUP_VN_UIDS[@]}")"
    subnet_ids_json="$(cleanup_array_json "${CLEANUP_SUBNET_UIDS[@]}")"
    pool_uids_json="$(cleanup_array_json "${CLEANUP_POOL_UIDS[@]}")"
    pool_ids_json="$(cleanup_array_json "${CLEANUP_POOL_IDS[@]}")"
    eip_uids_json="$(cleanup_array_json "${CLEANUP_EIP_UIDS[@]}")"
    eip_ids_json="$(cleanup_array_json "${CLEANUP_EIP_IDS[@]}")"
    attachment_uids_json="$(cleanup_array_json "${CLEANUP_ATTACHMENT_UIDS[@]}")"
    attachment_ids_json="$(cleanup_array_json "${CLEANUP_ATTACHMENT_IDS[@]}")"
    nat_gateway_uids_json="$(cleanup_array_json "${CLEANUP_NAT_GATEWAY_UIDS[@]}")"
    nat_gateway_ids_json="$(cleanup_array_json "${CLEANUP_NAT_GATEWAY_IDS[@]}")"
    jq --argjson vns "$vn_ids_json" --argjson subnets "$subnet_ids_json" \
        --argjson pools "$pool_uids_json" --argjson pool_ids "$pool_ids_json" \
        --argjson ips "$eip_uids_json" --argjson ip_ids "$eip_ids_json" \
        --argjson attachments "$attachment_uids_json" --argjson attachment_ids "$attachment_ids_json" \
        --argjson nat_gateways "$nat_gateway_uids_json" --argjson nat_gateway_ids "$nat_gateway_ids_json" '
      .virtual_networks |= map(select((.uid as $uid | ($vns | index($uid))) == null))
      | .subnets |= map(select((.uid as $uid | ($subnets | index($uid))) == null))
      | .external_ip_pools |= map(select(
          (.uid as $uid | ($pools | index($uid))) == null
          and (.fulfillment_id as $id | ($pool_ids | index($id))) == null))
      | .external_ips |= map(select(
          (.uid as $uid | ($ips | index($uid))) == null
          and (.fulfillment_id as $id | ($ip_ids | index($id))) == null))
      | .external_ip_attachments |= map(select(
          (.uid as $uid | ($attachments | index($uid))) == null
          and (.fulfillment_id as $id | ($attachment_ids | index($id))) == null))
      | .nat_gateways |= map(select(
          (.uid as $uid | ($nat_gateways | index($uid))) == null
          and (.fulfillment_id as $id | ($nat_gateway_ids | index($id))) == null))' \
        "$CURRENT_STATE_FILE" >"$BASELINE_STATE_FILE" \
        || die "Could not compute the unrelated provider-state baseline for cleanup"
    CLEANUP_DISCOVERY_COMPLETE=true
    if [[ "$SUITE_USES_SUBNET_DHCP" == true ]]; then
        CLEANUP_CLIENTS_COMPLETE=false
    fi

    info "Suite cleanup found ${#CLEANUP_NAT_GATEWAY_IDS[@]} NATGateways, ${#CLEANUP_ATTACHMENT_IDS[@]} ExternalIPAttachments (${#CLEANUP_SYNTHETIC_ATTACHMENT_IDS[@]} synthetic), ${#CLEANUP_EIP_IDS[@]} ExternalIPs, ${#CLEANUP_BMI_IDS[@]} legacy BMaaS instances, ${#CLEANUP_POOL_IDS[@]} test pools, ${#CREATED_SUBNET_IDS[@]} Subnets, and ${#CREATED_IDS[@]} VirtualNetworks."
    if [[ "$SUITE_USES_NAT_GATEWAY" == true ]]; then
        if ! cleanup_created_nat_gateways; then
            CLEANUP_CLIENTS_COMPLETE=false
            PRESERVE_E2E_RECOVERY_ARTIFACTS=true
            die "Could not clean up all test NATGateways; preserving clients, ExternalIPs, pool, Subnets, VirtualNetworks, endpoint, routes, and AAP configuration"
        fi
        if ! cleanup_nat_gateway_endpoint; then
            CLEANUP_CLIENTS_COMPLETE=false
            PRESERVE_E2E_RECOVERY_ARTIFACTS=true
            die "Could not remove the NATGateway test endpoint; preserving dependent test resources and AAP configuration"
        fi
    fi
    if [[ "${#CREATED_EXTERNAL_IP_ATTACHMENT_IDS[@]}" -gt 0 \
        || "${#CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_IDS[@]}" -gt 0 ]]; then
        cleanup_created_external_ip_attachments \
            || die "Could not detach all test ExternalIPAttachments; preserving ExternalIPs, Subnet, and VirtualNetwork"
    fi
    remove_external_ip_client_routes \
        || die "Could not remove test-only upstream routes; preserving ExternalIPs and network resources"
    if [[ "$SUITE_USES_SUBNET_DHCP" == true ]]; then
        CLEANUP_CLIENTS_COMPLETE=false
        cleanup_interrupted_dhcp_clients \
            || die "Could not offboard interrupted NetworkAttachments before releasing ExternalIPs"
    fi
    for index in "${!CLEANUP_POOL_IDS[@]}"; do
        EXTERNAL_IP_POOL_ID="${CLEANUP_POOL_IDS[$index]}"
        EXTERNAL_IP_POOL_API_ID="${CLEANUP_POOL_UIDS[$index]}"
        EXTERNAL_IP_POOL_CIDR="${CLEANUP_POOL_CIDRS[$index]}"
        EXTERNAL_IP_POOL_INITIAL_ALLOCATED="${pool_initial_allocated[$index]}"
        EXTERNAL_IP_POOL_INITIAL_AVAILABLE="${pool_initial_available[$index]}"
        EXTERNAL_IP_POOL_PENDING_CLEANUP=true
        mapfile -t CREATED_EXTERNAL_IP_IDS < <(jq -r '.[]' <<<"${CLEANUP_POOL_EIP_IDS_JSON[$index]}")
        if [[ "${#CREATED_EXTERNAL_IP_IDS[@]}" -gt 0 ]] && ! cleanup_created_external_ips; then
            die "Could not release all test ExternalIPs from pool ${EXTERNAL_IP_POOL_ID}"
        fi
        CREATED_EXTERNAL_IP_IDS=()
    done
    EXTERNAL_IP_POOL_ID=""
    EXTERNAL_IP_POOL_API_ID=""
    EXTERNAL_IP_POOL_CIDR=""
    EXTERNAL_IP_POOL_INITIAL_ENTRY=""
    EXTERNAL_IP_POOL_PENDING_CLEANUP=false
    if [[ "${#CREATED_BARE_METAL_INSTANCE_IDS[@]}" -gt 0 ]]; then
        cleanup_created_bare_metal_instances \
            || die "Could not offboard test BMaaS instances; preserving their Subnets and VirtualNetworks"
    fi
    info "Suite cleanup resource discovery is complete; the exit handler will delete Subnets before VirtualNetworks and verify provider cleanup."
}

supervisor_service_status_is_absent() {
    [[ "$2" == "$1: ERROR (no such process)" ]]
}

verify_suite_cleanup_provider_state() {
    local current collection uid before after entry namespace host_interface baseline_uids
    local parent_uid vlan_interface vlan_id config config_path service_status service_name service_file
    if ! current="$(state_snapshot)"; then
        printf 'Could not snapshot AgentlessNet state after suite cleanup\n' >&2
        return 1
    fi
    printf '%s\n' "$current" >"$CURRENT_STATE_FILE" || return 1

    for uid in "${CLEANUP_VN_UIDS[@]}"; do
        if jq -e --arg uid "$uid" 'any(.virtual_networks[]; .uid == $uid)
            or (all(.deleted_resources[]; .kind != "VirtualNetwork" or .api_id != $uid))' \
            <<<"$current" >/dev/null; then
            printf 'Deleted VirtualNetwork API ID %s remains in provider state or lacks a tombstone\n' "$uid" >&2
            return 1
        fi
    done
    for uid in "${CLEANUP_SUBNET_UIDS[@]}"; do
        if jq -e --arg uid "$uid" 'any(.subnets[]; .uid == $uid)
            or (all(.deleted_resources[]; .kind != "Subnet" or .api_id != $uid))' \
            <<<"$current" >/dev/null; then
            printf 'Deleted Subnet API ID %s remains in provider state or lacks a tombstone\n' "$uid" >&2
            return 1
        fi
    done
    for uid in "${CLEANUP_POOL_UIDS[@]}"; do
        if jq -e --arg uid "$uid" 'any(.external_ip_pools[]; .uid == $uid)
            or (all(.deleted_resources[]; .kind != "ExternalIPPool" or .api_id != $uid))' \
            <<<"$current" >/dev/null; then
            printf 'Deleted ExternalIPPool API ID %s remains in provider state or lacks a tombstone\n' "$uid" >&2
            return 1
        fi
    done
    for uid in "${CLEANUP_EIP_UIDS[@]}"; do
        if jq -e --arg uid "$uid" 'any(.external_ips[]; .uid == $uid)
            or (all(.deleted_resources[]; .kind != "ExternalIP" or .api_id != $uid))' \
            <<<"$current" >/dev/null; then
            printf 'Deleted ExternalIP API ID %s remains in provider state or lacks a tombstone\n' "$uid" >&2
            return 1
        fi
    done
    for uid in "${CLEANUP_ATTACHMENT_UIDS[@]}"; do
        if jq -e --arg uid "$uid" 'any(.external_ip_attachments[]; .uid == $uid)
            or (all(.deleted_resources[]; .kind != "ExternalIPAttachment" or .api_id != $uid))' \
            <<<"$current" >/dev/null; then
            printf 'Deleted ExternalIPAttachment API ID %s remains in provider state or lacks a tombstone\n' "$uid" >&2
            return 1
        fi
    done
    for uid in "${CLEANUP_NAT_GATEWAY_UIDS[@]}"; do
        if jq -e --arg uid "$uid" 'any(.nat_gateways[]; .uid == $uid)
            or (all(.deleted_resources[]; .kind != "NATGateway" or .api_id != $uid))' \
            <<<"$current" >/dev/null; then
            printf 'Deleted NATGateway API ID %s remains in provider state or lacks a tombstone\n' "$uid" >&2
            return 1
        fi
    done

    if [[ -s "$CLEANUP_STATE_FILE" ]]; then
        while IFS= read -r entry; do
            uid="$(jq -r '.uid' <<<"$entry")"
            namespace="$(jq -r '.namespace_name' <<<"$entry")"
            host_interface="$(jq -r '.host_interface' <<<"$entry")"
            local namespaces
            if ! namespaces="$(netnode ip netns list)"; then
                printf 'Could not inspect namespaces after deleting VirtualNetwork API ID %s\n' "$uid" >&2
                return 1
            fi
            if awk -v name="$namespace" '$1 == name { found=1 } END { exit !found }' \
                <<<"$namespaces"; then
                printf 'Deleted VirtualNetwork namespace %s remains on the network node\n' "$namespace" >&2
                return 1
            fi
            if netnode ip link show dev "$host_interface" >/dev/null 2>&1; then
                printf 'Deleted VirtualNetwork interface %s remains on the network node\n' "$host_interface" >&2
                return 1
            fi
            service_name="agentless-dhcp-${uid}"
            if service_status="$(netnode supervisorctl -c /etc/agentless-net/supervisord.conf \
                status "$service_name" 2>&1)"; then
                printf 'Deleted VirtualNetwork DHCP service remains for API ID %s\n' "$uid" >&2
                return 1
            fi
            if ! supervisor_service_status_is_absent "$service_name" "$service_status"; then
                printf 'Could not verify Supervisor state for deleted VirtualNetwork API ID %s\n' "$uid" >&2
                return 1
            fi
            if ! netnode test -d /etc/agentless-net/supervisor.d; then
                printf 'Could not inspect Supervisor program files after deleting VirtualNetwork API ID %s\n' "$uid" >&2
                return 1
            fi
            service_file="/etc/agentless-net/supervisor.d/${uid}.ini"
            if netnode test -f "$service_file"; then
                printf 'Deleted VirtualNetwork Supervisor config %s remains on the network node\n' \
                    "$service_file" >&2
                return 1
            fi
        done < <(jq -c --argjson uids "$(cleanup_array_json "${CLEANUP_VN_UIDS[@]}")" \
            '[.virtual_networks[] | select(.uid as $uid | ($uids | index($uid)) != null)][]' \
            "$CLEANUP_STATE_FILE")

        while IFS= read -r entry; do
            uid="$(jq -r '.uid' <<<"$entry")"
            parent_uid="$(jq -r '.virtual_network_uid' <<<"$entry")"
            vlan_interface="$(jq -r '.vlan_interface' <<<"$entry")"
            vlan_id="$(jq -r '.vlan_id' <<<"$entry")"
            namespace="$(jq -r --arg uid "$parent_uid" \
                '.virtual_networks[] | select(.uid == $uid) | .namespace_name' \
                "$CLEANUP_STATE_FILE")"
            if netnode ip netns exec "$namespace" ip link show dev "$vlan_interface" \
                >/dev/null 2>&1; then
                printf 'Deleted Subnet VLAN interface %s remains in namespace %s\n' \
                    "$vlan_interface" "$namespace" >&2
                return 1
            fi
            config_path="/etc/agentless-net/dhcp/${parent_uid}/dnsmasq.conf"
            if config="$(netnode cat "$config_path" 2>/dev/null)" \
                && grep -Fxq "interface=${vlan_interface}" <<<"$config"; then
                printf 'Deleted Subnet VLAN interface %s remains in DHCP configuration\n' \
                    "$vlan_interface" >&2
                return 1
            fi
            if ! (assert_vlan_on_switches "$vlan_id" false) >/dev/null 2>&1; then
                printf 'Deleted Subnet VLAN %s remains on a Cumulus switch\n' "$vlan_id" >&2
                return 1
            fi
        done < <(jq -c --argjson uids "$(cleanup_array_json "${CLEANUP_SUBNET_UIDS[@]}")" \
            '[.subnets[] | select(.uid as $uid | ($uids | index($uid)) != null)][]' \
            "$CLEANUP_STATE_FILE")
    fi

    assert_baseline_state_unchanged || return 1
    return 0
}

cleanup_created_virtual_networks() {
    local cleanup_incomplete=false
    local test_nat_gateways_clean=true
    local test_vns_clean=true test_subnets_clean=true test_external_ips_clean=true test_external_ip_pool_clean=true
    local test_external_ip_attachments_clean=true test_baremetal_instances_clean=true routes_clean=true
    local id selector current
    if [[ "$SUITE_USES_NAT_GATEWAY" == true ]] && ! cleanup_created_nat_gateways; then
        test_nat_gateways_clean=false
        printf 'ERROR: preserving clients, ExternalIPs, pool, Subnets, VirtualNetworks, endpoint, routes, and AAP configuration because NATGateway cleanup is incomplete\n' >&2
        cleanup_incomplete=true
    elif [[ "$SUITE_USES_NAT_GATEWAY" == true ]] && ! cleanup_nat_gateway_endpoint; then
        test_nat_gateways_clean=false
        printf 'ERROR: preserving test dependencies and AAP configuration because NATGateway endpoint cleanup is incomplete\n' >&2
        cleanup_incomplete=true
    fi
    if [[ "$test_nat_gateways_clean" == true ]] && ! cleanup_created_external_ip_attachments; then
        test_external_ip_attachments_clean=false
        printf 'ERROR: preserving test ExternalIPs, DHCP target, Subnet, VirtualNetwork, route, and provider state because detach cleanup is incomplete\n' >&2
        cleanup_incomplete=true
    elif [[ "$test_nat_gateways_clean" != true ]]; then
        test_external_ip_attachments_clean=false
    fi
    if [[ "$test_nat_gateways_clean" == true && "$test_external_ip_attachments_clean" == true ]] \
        && ! remove_external_ip_client_routes; then
        routes_clean=false
        printf 'ERROR: preserving test ExternalIPs and network resources because upstream route cleanup is incomplete\n' >&2
        cleanup_incomplete=true
    fi
    if [[ "$test_nat_gateways_clean" == true && "$test_external_ip_attachments_clean" == true \
        && "$routes_clean" == true ]] \
        && ! cleanup_created_external_ips; then
        test_external_ips_clean=false
        printf 'ERROR: preserving test ExternalIPs and provider state because cleanup is incomplete\n' >&2
        cleanup_incomplete=true
    fi
    if [[ "$test_nat_gateways_clean" == true && "$test_external_ips_clean" == true \
        && "$test_external_ip_attachments_clean" == true && "$routes_clean" == true \
        && "${#CREATED_BARE_METAL_INSTANCE_IDS[@]}" -gt 0 ]] \
        && ! cleanup_created_bare_metal_instances; then
        test_baremetal_instances_clean=false
        printf 'ERROR: preserving target Subnet and VirtualNetwork because legacy BMaaS cleanup is incomplete\n' >&2
        cleanup_incomplete=true
    fi
    if [[ "$test_nat_gateways_clean" == true && "$test_external_ip_attachments_clean" == true \
        && "$routes_clean" == true \
        && "$test_external_ips_clean" == true \
        && "$test_baremetal_instances_clean" == true ]] && ! cleanup_created_subnets; then
        test_subnets_clean=false
        printf 'ERROR: test-owned Subnet cleanup is incomplete; preserving its provider and DHCP state for recovery\n' >&2
        cleanup_incomplete=true
    elif [[ "$test_nat_gateways_clean" != true || "$test_external_ip_attachments_clean" != true || "$routes_clean" != true \
        || "$test_external_ips_clean" != true \
        || "$test_baremetal_instances_clean" != true ]]; then
        test_subnets_clean=false
    fi
    if [[ "$test_nat_gateways_clean" == true && "$test_subnets_clean" == true \
        && -n "$CLI_BIN" && -x "$CLI_BIN" \
        && -n "$CLI_CONFIG_DIR" && -d "$CLI_CONFIG_DIR" ]]; then
        for id in "${CREATED_IDS[@]}"; do
            local selector current
            selector="$(label_selector "$id")"
            if current="$(oc get virtualnetworks -n "$NETWORKING_NAMESPACE" -l "$selector" -o json 2>/dev/null)" \
                && [[ "$(jq -r '.items | length' <<<"$current")" != 0 ]]; then
                info "Cleaning up test-owned VirtualNetwork UUID ${id}..."
                if "$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" \
                    delete virtualnetwork "$id" >/dev/null 2>&1; then
                    for ((attempt = 1; attempt <= 120; attempt++)); do
                        current="$(oc get virtualnetworks -n "$NETWORKING_NAMESPACE" -l "$selector" -o json 2>/dev/null || true)"
                        if [[ -n "$current" ]] && [[ "$(jq -r '.items | length' <<<"$current")" == 0 ]]; then
                            break
                        fi
                        sleep 5
                    done
                else
                    printf 'WARNING: CLI cleanup failed for test-owned UUID %s\n' "$id" >&2
                fi
            fi
        done
    fi
    for id in "${CREATED_IDS[@]}"; do
        selector="$(label_selector "$id")"
        if ! current="$(oc get virtualnetworks -n "$NETWORKING_NAMESPACE" -l "$selector" -o json 2>/dev/null)" \
            || [[ "$(jq -r '.items | length' <<<"$current")" != 0 ]]; then
            test_vns_clean=false
        fi
    done
    if [[ "$test_nat_gateways_clean" == true && "$test_external_ip_attachments_clean" == true \
        && "$routes_clean" == true && "$test_external_ips_clean" == true \
        && "$test_baremetal_instances_clean" == true && "$test_subnets_clean" == true \
        && "$test_vns_clean" == true ]]; then
        if [[ "${CLEANUP_MODE:-false}" == true && "${#CLEANUP_POOL_IDS[@]}" -gt 0 ]]; then
            for index in "${!CLEANUP_POOL_IDS[@]}"; do
                EXTERNAL_IP_POOL_ID="${CLEANUP_POOL_IDS[$index]}"
                EXTERNAL_IP_POOL_API_ID="${CLEANUP_POOL_UIDS[$index]}"
                EXTERNAL_IP_POOL_CIDR="${CLEANUP_POOL_CIDRS[$index]}"
                EXTERNAL_IP_POOL_INITIAL_ENTRY="${CLEANUP_POOL_INITIAL_ENTRIES[$index]}"
                EXTERNAL_IP_POOL_PENDING_CLEANUP=true
                if ! cleanup_created_external_ip_pool; then
                    test_external_ip_pool_clean=false
                    printf 'ERROR: preserving test pool %s after Subnet and VirtualNetwork cleanup failed\n' \
                        "$EXTERNAL_IP_POOL_ID" >&2
                    cleanup_incomplete=true
                    break
                fi
            done
            if [[ "${#CLEANUP_PENDING_POOL_IDS[@]}" -gt 0 ]]; then
                test_external_ip_pool_clean=false
                cleanup_incomplete=true
            fi
        elif [[ "$EXTERNAL_IP_POOL_PENDING_CLEANUP" == true ]]; then
            if ! cleanup_created_external_ip_pool; then
                test_external_ip_pool_clean=false
                cleanup_incomplete=true
            fi
        fi
    else
        test_external_ip_pool_clean=false
    fi
    EXTERNAL_IP_POOL_ID=""
    EXTERNAL_IP_POOL_API_ID=""
    EXTERNAL_IP_POOL_CIDR=""
    EXTERNAL_IP_POOL_INITIAL_ENTRY=""
    EXTERNAL_IP_POOL_PENDING_CLEANUP=false
    if [[ "${CLEANUP_MODE:-false}" == true \
        && "${CLEANUP_DISCOVERY_COMPLETE:-false}" == true \
        && "$test_nat_gateways_clean" == true \
        && "$test_external_ip_attachments_clean" == true && "$routes_clean" == true \
        && "$test_external_ips_clean" == true \
        && "$test_external_ip_pool_clean" == true && "$test_baremetal_instances_clean" == true \
        && "$test_subnets_clean" == true \
        && "$test_vns_clean" == true ]]; then
        if ! verify_suite_cleanup_provider_state; then
            test_vns_clean=false
            cleanup_incomplete=true
        fi
    fi
    if [[ "$test_nat_gateways_clean" == true \
        && "$test_external_ip_attachments_clean" == true && "$routes_clean" == true \
        && "$test_external_ips_clean" == true && "$test_external_ip_pool_clean" == true \
        && "$test_baremetal_instances_clean" == true \
        && "$test_subnets_clean" == true \
        && "$test_vns_clean" == true ]]; then
        if ! restore_dhcp_supervisor; then
            printf 'ERROR: could not stop the temporary DHCP Supervisor or remove its owned configuration\n' >&2
            cleanup_incomplete=true
        fi
        if ! remove_netnode_public_key; then
            printf 'ERROR: could not remove the temporary public key from the Containerlab net-node\n' >&2
            cleanup_incomplete=true
        fi
        if ! restore_containerlab_netnode_access; then
            printf 'ERROR: could not stop the temporary Containerlab SSH daemon or restore sudoers\n' >&2
            cleanup_incomplete=true
        fi
        if ! remove_containerlab_switch_keys; then
            printf 'ERROR: could not remove the temporary public key from the Containerlab Cumulus switches\n' >&2
            cleanup_incomplete=true
        fi
        if ! restore_containerlab_switch_access; then
            printf 'ERROR: could not restore sudoers on the Containerlab Cumulus switches\n' >&2
            cleanup_incomplete=true
        fi
        if ! restore_netnode_download_network; then
            printf 'ERROR: could not disconnect the temporary Docker bridge from the Containerlab network node\n' >&2
            cleanup_incomplete=true
        fi
        if [[ "$SUITE_USES_NAT_GATEWAY" == true ]] && ! restore_nat_gateway_uplink; then
            printf 'ERROR: could not restore the original NATGateway AAP uplink setting\n' >&2
            cleanup_incomplete=true
        fi
        if ! restore_provider_inventory_config; then
            printf 'ERROR: could not restore the original network-fulfillment-ig inventory state\n' >&2
            cleanup_incomplete=true
        fi
        if ! restore_aap_ssh_key; then
            printf 'ERROR: failed to restore the original AAP networking Secret data\n' >&2
            cleanup_incomplete=true
        fi
    else
        if [[ "$test_nat_gateways_clean" != true ]]; then
            printf 'ERROR: preserving clients, endpoints, routes, ExternalIPs, Subnets, VirtualNetworks, and AAP configuration because NATGateway cleanup is incomplete\n' >&2
        elif [[ "$test_external_ip_pool_clean" != true ]]; then
            printf 'ERROR: preserving AAP inventory and provider access because ExternalIPPool cleanup is incomplete\n' >&2
        elif [[ "$test_external_ip_attachments_clean" != true ]]; then
            printf 'ERROR: preserving EIPs, DHCP target, Subnet, VirtualNetwork, provider state, and route because ExternalIPAttachment cleanup is incomplete\n' >&2
        elif [[ "$routes_clean" != true ]]; then
            printf 'ERROR: preserving ExternalIPs and network resources because upstream route cleanup is incomplete\n' >&2
        elif [[ "$test_external_ips_clean" != true ]]; then
            printf 'ERROR: preserving test ExternalIPs and provider access because ExternalIP cleanup is incomplete\n' >&2
        elif [[ "$test_baremetal_instances_clean" != true ]]; then
            printf 'ERROR: preserving Subnet and VirtualNetwork because BMaaS cleanup is incomplete\n' >&2
        elif [[ "$test_subnets_clean" != true ]]; then
            printf 'ERROR: preserving VirtualNetwork and provider access because Subnet cleanup is incomplete\n' >&2
        else
            printf 'ERROR: test-owned VirtualNetwork cleanup is incomplete; the Containerlab fabric is retained for recovery\n' >&2
        fi
        cleanup_incomplete=true
    fi
    if [[ "$cleanup_incomplete" == true ]]; then
        PRESERVE_E2E_RECOVERY_ARTIFACTS=true
        printf 'Recovery artifacts and provider credentials are preserved in %s\n' "$TEMP_DIR" >&2
        return 1
    fi
    return 0
}

export_dhcp_debug_artifacts() {
    local artifact copied=false
    [[ "$VLAN_E2E_DEBUG" == true ]] || return 0
    [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" && -n "$DEBUG_ARTIFACT_DIR" ]] || return 0
    if declare -F stop_dhcp_debug_captures >/dev/null; then
        stop_dhcp_debug_captures || return 1
    fi
    for artifact in \
        "$TEMP_DIR"/dhcp-debug-*.pcap \
        "$TEMP_DIR"/dhcp-debug-*.tcpdump.log \
        "$TEMP_DIR"/dhcp-debug-context-*.txt \
        "$TEMP_DIR"/dhcp-client-b1-runtime-*.txt \
        "$TEMP_DIR"/dhcp-client-b1-forwarding-*.log \
        "$TEMP_DIR"/client-b1-*-udhcpc.log \
        "$TEMP_DIR"/client-b1-*-lease.json; do
        [[ -f "$artifact" ]] || continue
        cp -- "$artifact" "$DEBUG_ARTIFACT_DIR/${artifact##*/}" || return 1
        chmod 0600 "$DEBUG_ARTIFACT_DIR/${artifact##*/}" || return 1
        copied=true
    done
    if [[ "$copied" == true ]]; then
        info "DHCP debug artifacts saved in ${DEBUG_ARTIFACT_DIR}"
    elif [[ "$DEBUG_ARTIFACT_DIR_GENERATED" == true ]]; then
        rmdir "$DEBUG_ARTIFACT_DIR" 2>/dev/null || true
        DEBUG_ARTIFACT_DIR=""
    fi
}

write_run_evidence() {
    local status="$1" cleanup_status="$2" switch
    local switch_rows
    [[ "$RUN_DIR_CREATED" == true && -n "$VLAN_E2E_RUN_DIR" ]] || return 0
    switch_rows="$VLAN_E2E_RUN_DIR/switches.jsonl"
    : >"$switch_rows"
    if [[ -n "$SWITCH_MANIFEST_FILE" && -f "$SWITCH_MANIFEST_FILE" ]]; then
        while IFS= read -r switch; do
            [[ -n "$switch" ]] || continue
            local container_state guest_version candidate_diff bridge_state
            container_state="$(docker inspect -f '{{.State.Status}}/{{if .State.Health}}{{.State.Health.Status}}{{else}}missing{{end}}/{{.Image}}' "$switch" 2>/dev/null || printf 'missing')"
            guest_version="unavailable"
            candidate_diff="unavailable"
            bridge_state="unavailable"
            if [[ -f "$CUMULUS_SSH_CONFIG_FILE" ]]; then
                guest_version="$(switch_admin_user_exec "$switch" sh -c '. /etc/os-release; printf "%s" "$VERSION_ID"' 2>/dev/null || printf 'unavailable')"
                candidate_diff="$(switch_nvue_diff admin "$switch" 2>/dev/null || printf 'unavailable')"
                bridge_state="$(switch_admin_user_exec "$switch" /usr/sbin/bridge -j vlan show 2>/dev/null || printf 'unavailable')"
            fi
            jq -nc --arg name "$switch" --arg container "$container_state" \
                --arg guest_version "$guest_version" --arg candidate_diff "$candidate_diff" \
                --arg bridge_state "$bridge_state" \
                '{name:$name,container:$container,guest_version:$guest_version,candidate_diff:$candidate_diff,bridge_state:$bridge_state}' \
                >>"$switch_rows" || return 1
        done < <(jq -r '.switches[].name' "$SWITCH_MANIFEST_FILE")
    fi
    python3 - "$VLAN_E2E_RUN_DIR/summary.json" "$RUN_STARTED_AT_UTC" \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$status" "$cleanup_status" "$CURRENT_STAGE" \
        "$VLAN_E2E_SUITE" "$CURRENT_BRANCH" \
        "$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || printf 'unknown')" \
        "$(git -C "$REPO_ROOT" log -1 --format=%H -- osac-aap osac-operator proto 2>/dev/null || true)" \
        "$AAP_PROJECT_GIT_BRANCH" "$AAP_PROJECT_EXPECTED_REVISION" \
        "$CUMULUS_VERSION" "$CUMULUS_VX_IMAGE" "$CUMULUS_IMAGE_ID" \
        "$CUMULUS_IMAGE_PROVENANCE_FILE" "$switch_rows" <<'PY'
import json
import pathlib
import sys

(
    output_path,
    started_at,
    finished_at,
    exit_status,
    cleanup_status,
    failed_stage,
    suite,
    branch,
    repository_sha,
    runtime_sha,
    aap_project_branch,
    aap_project_revision,
    cumulus_version,
    cumulus_image,
    cumulus_image_id,
    provenance_path,
    switches_path,
) = sys.argv[1:]
provenance = None
if provenance_path and pathlib.Path(provenance_path).is_file():
    provenance = json.loads(pathlib.Path(provenance_path).read_text())
switches = []
switches_file = pathlib.Path(switches_path)
if switches_file.is_file():
    switches = [json.loads(line) for line in switches_file.read_text().splitlines() if line]
summary = {
    "started_at_utc": started_at,
    "finished_at_utc": finished_at,
    "exit_status": int(exit_status),
    "cleanup_status": int(cleanup_status),
    "failed_stage": failed_stage,
    "suite": suite,
    "repository": {"branch": branch, "sha": repository_sha, "runtime_sha": runtime_sha},
    "aap_project": {"branch": aap_project_branch, "expected_revision": aap_project_revision},
    "cumulus": {
        "expected_version": cumulus_version,
        "image": cumulus_image,
        "image_id": cumulus_image_id,
        "provenance": provenance,
    },
    "switches": switches,
}
path = pathlib.Path(output_path)
path.write_text(json.dumps(summary, indent=2) + "\n")
path.chmod(0o600)
switches_file.unlink(missing_ok=True)
PY
}


bmaas_host_state_file() {
    printf '%s\n' "${BMAAS_HOST_STATE_FILE:-${REPO_ROOT}/.artifacts/agentless-net-lab/hosts.json}"
}

bmaas_activate_ironic() {
    local attempt provisioning_pods webhook_ips
    info "Activating Ironic before the OSAC BMaaS preflight..."
    oc apply -f - <<'EOF'
apiVersion: metal3.io/v1alpha1
kind: Provisioning
metadata:
  name: provisioning-configuration
spec:
  provisioningNetwork: "Disabled"
  disableVirtualMediaTLS: true
  watchAllNamespaces: true
EOF

    # `oc wait --for=create` fails when the selector has no matches yet;
    # the Provisioning resource starts these pods asynchronously.
    provisioning_pods=""
    for ((attempt = 1; attempt <= 60; attempt++)); do
        provisioning_pods="$(oc get pods -n openshift-machine-api \
            -l baremetal.openshift.io/cluster-baremetal-operator=metal3-state -o name)"
        [[ -n "$provisioning_pods" ]] && break
        sleep 5
    done
    [[ -n "$provisioning_pods" ]] \
        || die "Metal3 pods did not appear after BMaaS Ironic activation"
    oc wait --for=condition=Ready pods \
        -l baremetal.openshift.io/cluster-baremetal-operator=metal3-state \
        -n openshift-machine-api --timeout=600s >/dev/null

    webhook_ips=""
    for ((attempt = 1; attempt <= 60; attempt++)); do
        webhook_ips="$(oc get endpoints baremetal-operator-webhook-service \
            -n openshift-machine-api -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null || true)"
        [[ -n "$webhook_ips" ]] && break
        sleep 5
    done
    [[ -n "$webhook_ips" ]] \
        || die "Metal3 BareMetalHost webhook did not become ready after Ironic activation"
}

# The lab leaves run Cumulus inside a boxen QEMU guest, so the switch ports
# live in the guest and the container only holds tap devices. Containerlab
# wires the ports it deploys with ingress redirect filters; a veth created
# after deployment (as the BMaaS host links are) is a dead end until the
# same two-way wiring exists. Without it the host's frames stop inside the
# switch container and no DHCP request ever reaches the fabric.
bmaas_wire_host_link_to_switch_guest() {
    local switch="$1" switch_port="$2"
    local guest_nic guest_args tap
    docker inspect "$switch" >/dev/null 2>&1 \
        || die "The Containerlab switch ${switch} is missing"
    if ! docker exec "$switch" sh -c 'pgrep qemu-system >/dev/null'; then
        # A container-based switch terminates the port in the container.
        return 0
    fi
    guest_args="$(docker exec "$switch" sh -c \
        'tr "\0" "\n" < /proc/$(pgrep qemu-system | head -n 1)/cmdline')" \
        || die "Could not read the ${switch} guest command line"
    guest_nic="$(printf 'p%03d' "${switch_port#swp}")"
    grep -Eq "^virtio-net-pci,netdev=${guest_nic}," <<<"$guest_args" \
        || die "The ${switch} guest has no ${switch_port} port; refusing to wire a dead BMaaS link"
    tap="$(awk -F, -v id="${guest_nic}" '
        $1 == "tap" && $2 == "id=" id {
            for (field = 3; field <= NF; field++) {
                if ($field ~ /^ifname=/) {
                    sub(/^ifname=/, "", $field)
                    print $field
                    exit
                }
            }
        }
    ' <<<"$guest_args")"
    [[ -n "$tap" ]] \
        || die "Could not resolve the ${switch} guest tap for ${switch_port}"
    docker exec "$switch" ip link show "$tap" >/dev/null 2>&1 \
        || die "The ${switch} guest tap ${tap} for ${switch_port} is missing"
    docker exec "$switch" sh -c '
        set -eu
        port=$1
        tap=$2
        wire() {
            from=$1
            to=$2
            if tc filter show dev "$from" ingress 2>/dev/null | grep -q mirred; then
                if tc filter show dev "$from" ingress 2>/dev/null \
                    | grep -Eq "device ${to}([^0-9]|$)"; then
                    return 0
                fi
                tc filter del dev "$from" ingress
            fi
            tc qdisc add dev "$from" ingress 2>/dev/null || true
            tc filter add dev "$from" ingress matchall action mirred egress redirect dev "$to"
        }
        ip link set dev "$port" up
        ip link set dev "$tap" up
        wire "$port" "$tap"
        wire "$tap" "$port"
        ' bmaas-switch-port "$switch_port" "$tap" \
        || die "Could not wire ${switch}/${switch_port} into guest port ${tap}"
    info "Wired the ${switch}/${switch_port} BMaaS link into guest port ${tap}."
}

bmaas_vm_storage_pool_name() {
    printf 'bmh-%s\n' "$MGMT_CLONE_NAME"
}

bmaas_vm_disk_dir() {
    printf '%s\n' "${BMAAS_VM_DISK_DIR:-/tmp/virtual-bmh-disks-${MGMT_CLONE_NAME}}"
}

bmaas_ensure_vm_storage_pool() {
    local pool dir existing_target pool_info pool_xml pool_state
    pool="$(bmaas_vm_storage_pool_name)"
    dir="$(bmaas_vm_disk_dir)"
    mkdir -p "$dir" || die "Could not create the virtual BMH disk directory ${dir}"
    chmod 0755 "$dir" || die "Could not set permissions on ${dir}"
    if virsh pool-info "$pool" >/dev/null 2>&1; then
        pool_xml="$(virsh pool-dumpxml "$pool")" \
            || die "Could not inspect libvirt storage pool ${pool}"
        existing_target="$(sed -n 's:.*<path>\(.*\)</path>.*:\1:p' <<<"$pool_xml")"
        [[ "${existing_target%/}" == "${dir%/}" ]] \
            || die "Libvirt storage pool ${pool} targets ${existing_target:-unknown}, not ${dir}"
    else
        virsh pool-define-as "$pool" dir --target "$dir" >/dev/null \
            || die "Could not define libvirt storage pool ${pool}"
    fi
    pool_info="$(virsh pool-info "$pool")" \
        || die "Could not inspect libvirt storage pool ${pool}"
    pool_state="$(awk '/^State:/ { print $2; exit }' <<<"$pool_info")"
    if [[ "$pool_state" != running ]]; then
        virsh pool-start "$pool" >/dev/null \
            || die "Could not start libvirt storage pool ${pool}"
    fi
}

bmaas_create_virtual_bmh() {
    local name="$1" mac="$2" bridge="$3"
    local disk_dir disk_path vars_path domain_xml
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] \
        || die "Refusing unsafe virtual BMH name ${name}"
    [[ "$mac" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] \
        || die "Refusing invalid virtual BMH MAC ${mac}"
    [[ -f /usr/share/OVMF/OVMF_CODE.secboot.fd && -f /usr/share/OVMF/OVMF_VARS.fd ]] \
        || die "The OVMF UEFI firmware files required for the virtual BMH are missing"
    bmaas_ensure_vm_storage_pool
    disk_dir="$(bmaas_vm_disk_dir)"
    disk_path="${disk_dir}/${name}.qcow2"
    vars_path="${disk_dir}/${name}-VARS.fd"
    [[ ! -e "$disk_path" && ! -e "$vars_path" ]] \
        || die "Partial virtual BMH storage already exists for ${name}"
    qemu-img create -f qcow2 "$disk_path" "$BMAAS_VM_DISK_SIZE" >/dev/null \
        || die "Could not create the virtual BMH disk ${disk_path}"
    cp /usr/share/OVMF/OVMF_VARS.fd "$vars_path" \
        || die "Could not create the virtual BMH UEFI variables ${vars_path}"
    chmod 0600 "$vars_path" || die "Could not restrict ${vars_path}"
    domain_xml="$(cat <<EOF
<domain type='kvm'>
  <name>${name}</name>
  <memory unit='MiB'>${BMAAS_HOST_MEMORY_MIB:-8192}</memory>
  <vcpu>${BMAAS_HOST_CPU:-4}</vcpu>
  <os>
    <type arch='x86_64' machine='q35'>hvm</type>
    <loader readonly='yes' secure='yes' type='pflash'>/usr/share/OVMF/OVMF_CODE.secboot.fd</loader>
    <nvram>${vars_path}</nvram>
    <boot dev='network'/>
    <boot dev='hd'/>
  </os>
  <cpu mode='host-passthrough' check='none' migratable='on'/>
  <features>
    <acpi/>
    <apic/>
  </features>
  <devices>
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2'/>
      <source file='${disk_path}'/>
      <target dev='vda' bus='virtio'/>
    </disk>
    <interface type='bridge'>
      <mac address='${mac}'/>
      <source bridge='${bridge}'/>
      <model type='virtio'/>
    </interface>
    <console type='pty'/>
  </devices>
</domain>
EOF
)" || die "Could not render the virtual BMH domain definition"
    virsh define /dev/stdin >/dev/null <<<"$domain_xml" \
        || die "Could not define the virtual BMH ${name}"
    info "Created virtual BMH ${name} with one NIC ${mac} on ${bridge}."
}

# Normalize a carried-over virtual BMH to the single-NIC lab layout. The
# original boot NIC moves to the dedicated BMaaS bridge; only the known
# lab-added data NIC is removed. Mutation requires the VM powered off and the
# BMH unclaimed so no running worker is changed underneath OSAC.
bmaas_normalize_host_nic() {
    local bmh_name="$1" bmh_namespace="$2" bridge="$3"
    local boot_mac bmh_json vm_state entry_type entry_source entry_mac entry_line
    local boot_type="" boot_source="" other_type="" other_source="" other_mac=""
    local -a entries=()
    boot_mac="$(oc get bmh "$bmh_name" -n "$bmh_namespace" -o jsonpath='{.spec.bootMACAddress}' 2>/dev/null \
        | tr 'A-F' 'a-f')" || die "Could not read the boot MAC of BareMetalHost ${bmh_name}"
    [[ "$boot_mac" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] \
        || die "BareMetalHost ${bmh_name} has no valid bootMACAddress: ${boot_mac:-unset}"
    mapfile -t entries < <(virsh domiflist "$bmh_name" 2>/dev/null \
        | awk 'NR > 2 && NF >= 5 { print $2 " " $3 " " $5 }')
    ((${#entries[@]} > 0)) || die "Virtual BMH ${bmh_name} has no network interfaces"
    if ((${#entries[@]} == 1)); then
        read -r boot_type entry_source entry_mac <<<"${entries[0]}"
        entry_mac="${entry_mac,,}"
        [[ "$entry_mac" == "$boot_mac" && "$entry_source" == "$bridge" ]] \
            || die "Virtual BMH ${bmh_name} has one NIC ${entry_mac} on ${entry_source}, expected boot NIC ${boot_mac} on ${bridge}"
        return 0
    fi
    for entry_line in "${entries[@]}"; do
        read -r entry_type entry_source entry_mac <<<"$entry_line"
        entry_mac="${entry_mac,,}"
        if [[ "$entry_mac" == "$boot_mac" ]]; then
            [[ -z "$boot_source" ]] \
                || die "Virtual BMH ${bmh_name} has duplicate boot NIC ${boot_mac}"
            boot_type="$entry_type"
            boot_source="$entry_source"
        elif [[ "$entry_mac" == "$BMAAS_LEGACY_FABRIC_MAC" ]]; then
            [[ "$entry_source" == "$bridge" && -z "$other_mac" ]] \
                || die "Virtual BMH ${bmh_name} has unexpected lab-added NIC ${entry_mac} on ${entry_source}"
            other_type="$entry_type"
            other_source="$entry_source"
            other_mac="$entry_mac"
        else
            die "Virtual BMH ${bmh_name} has unexpected NIC ${entry_mac} on ${entry_source}; inspect the lab before changing it"
        fi
    done
    [[ -n "$boot_source" ]] \
        || die "Virtual BMH ${bmh_name} has no NIC with its BMH boot MAC ${boot_mac}"
    if [[ "$boot_source" == "$bridge" && -z "$other_mac" ]]; then
        return 0
    fi
    vm_state="$(virsh domstate "$bmh_name" 2>/dev/null)" \
        || die "Could not inspect virtual BMH ${bmh_name}"
    [[ "$vm_state" == "shut off" ]] \
        || die "Virtual BMH ${bmh_name} must be powered off to migrate its NIC layout"
    bmh_json="$(oc get bmh "$bmh_name" -n "$bmh_namespace" -o json)" \
        || die "Could not read BareMetalHost ${bmh_name}"
    jq -e '(.spec.consumerRef // null) == null and (.metadata.deletionTimestamp // null) == null' \
        <<<"$bmh_json" >/dev/null \
        || die "BareMetalHost ${bmh_name} is claimed or deleting; refusing NIC migration"
    info "Normalizing virtual BMH ${bmh_name} to one NIC: boot NIC ${boot_mac} on ${bridge}..."
    if [[ -n "$other_mac" ]]; then
        virsh detach-interface "$bmh_name" "$other_type" --mac "$other_mac" --config >/dev/null \
            || die "Could not remove legacy lab-added NIC ${other_mac} from ${bmh_name}"
    fi
    if [[ "$boot_source" != "$bridge" ]]; then
        virsh detach-interface "$bmh_name" "$boot_type" --mac "$boot_mac" --config >/dev/null \
            || die "Could not detach boot NIC ${boot_mac} from ${bmh_name}"
        virsh attach-interface --domain "$bmh_name" --type bridge --source "$bridge" \
            --model virtio --mac "$boot_mac" --config >/dev/null \
            || die "Could not attach boot NIC ${boot_mac} to ${bridge}"
    fi
    local current_macs current_sources
    current_macs="$(virsh domiflist "$bmh_name" | awk 'NR > 2 && NF >= 5 { print tolower($5) }')"
    current_sources="$(virsh domiflist "$bmh_name" | awk 'NR > 2 && NF >= 5 { print $3 }')"
    [[ "$current_macs" == "$boot_mac" && "$current_sources" == "$bridge" ]] \
        || die "Virtual BMH ${bmh_name} did not converge to boot NIC ${boot_mac} on ${bridge}"
}

bmaas_redfish_bmc_address() {
    local current="$1"
    python3 - "$current" "$HUB_HOST_ADDRESS" "$SUSHY_PORT" <<'PY'
import sys
from urllib.parse import urlsplit, urlunsplit

current, address, port = sys.argv[1:]
parsed = urlsplit(current)
if parsed.scheme != "redfish-virtualmedia+http" or not parsed.path.startswith("/redfish/v1/Systems/"):
    raise SystemExit(f"unexpected BareMetalHost BMC address {current!r}")
if parsed.query or parsed.fragment or not parsed.netloc:
    raise SystemExit(f"BareMetalHost BMC address is not a plain system URL: {current!r}")
print(urlunsplit((parsed.scheme, f"{address}:{port}", parsed.path, "", "")))
PY
}

bmaas_update_sushy_config() {
    local config_file="$1" listen_ip="$2" listen_port="$3" status
    local config_dir
    config_dir="$(dirname "$config_file")"
    mkdir -p "$config_dir" || return 1
    chmod 0700 "$config_dir" || return 1
    status="$(python3 - "$config_file" "$listen_ip" "$listen_port" "$MGMT_CLONE_NAME" <<'PY'
import os
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
listen_ip, listen_port, clone_name = sys.argv[2:]
created = not path.exists()
if created:
    content = f'''SUSHY_EMULATOR_LISTEN_IP = "{listen_ip}"
SUSHY_EMULATOR_LISTEN_PORT = {listen_port}
SUSHY_EMULATOR_SSL_CERT = None
SUSHY_EMULATOR_SSL_KEY = None
SUSHY_EMULATOR_LIBVIRT_URI = "qemu:///system"
SUSHY_EMULATOR_IGNORE_BOOT_DEVICE = False
SUSHY_EMULATOR_STORAGE_POOL = "bmh-{clone_name}"
SUSHY_EMULATOR_BOOT_LOADER_MAP = {{
    "UEFI": {{
        "x86_64": "/usr/share/OVMF/OVMF_CODE.secboot.fd"
    }},
    "Legacy": {{
        "x86_64": None
    }}
}}
'''
else:
    content = path.read_text()
replacements = {
    "SUSHY_EMULATOR_LISTEN_IP": f'"{listen_ip}"',
    "SUSHY_EMULATOR_LISTEN_PORT": listen_port,
}
lines = []
seen = set()
for line in content.splitlines():
    key = line.split("=", 1)[0].strip() if "=" in line else ""
    if key in replacements:
        if key not in seen:
            lines.append(f"{key} = {replacements[key]}")
            seen.add(key)
    else:
        lines.append(line)
for key, value in replacements.items():
    if key not in seen:
        lines.append(f"{key} = {value}")
updated = "\n".join(lines) + "\n"
if not created and updated == content:
    print("unchanged")
else:
    temp = path.with_name(path.name + ".tmp")
    temp.write_text(updated)
    temp.chmod(0o600)
    os.replace(temp, path)
    print("created" if created else "changed")
PY
)" || return 1
    printf '%s\n' "$status"
}

bmaas_sushy_healthy() {
    curl -fsS --connect-timeout 2 --max-time 5 \
        "http://${HUB_HOST_ADDRESS}:${SUSHY_PORT}/redfish/v1/" >/dev/null 2>&1
}

bmaas_process_running() {
    local pid="$1"
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    ! grep -q '^State:[[:space:]]*Z' "/proc/${pid}/status" 2>/dev/null
}

stop_bmaas_sushy_emulator() {
    local config_file="$1" pid_file="$2" pid attempt alive cmdline
    local -a pids=() candidates=()
    if [[ -f "$pid_file" ]]; then
        pid="$(cat "$pid_file" 2>/dev/null || true)"
        [[ -n "$pid" ]] && candidates+=("$pid")
    fi
    while IFS= read -r pid; do
        [[ -n "$pid" ]] && candidates+=("$pid")
    done < <(pgrep -f -- "sushy-emulator --config ${config_file}" 2>/dev/null || true)
    for pid in "${candidates[@]}"; do
        bmaas_process_running "$pid" || continue
        [[ "$pid" != "$$" && -r "/proc/${pid}/cmdline" ]] || continue
        if [[ " ${pids[*]} " == *" ${pid} "* ]]; then
            continue
        fi
        cmdline="$(tr '\0' '\n' <"/proc/${pid}/cmdline" 2>/dev/null || true)"
        if grep -Eq '(^|/)sushy-emulator$' <<<"$cmdline" \
            && grep -Fxq -- "$config_file" <<<"$cmdline"; then
            pids+=("$pid")
        fi
    done
    if ((${#pids[@]} == 0)); then
        rm -f "$pid_file"
        return 0
    fi
    for pid in "${pids[@]}"; do
        kill -TERM "$pid" 2>/dev/null || true
    done
    for ((attempt = 1; attempt <= 20; attempt++)); do
        alive=false
        for pid in "${pids[@]}"; do
            if bmaas_process_running "$pid"; then
                alive=true
            fi
        done
        [[ "$alive" == true ]] || break
        sleep 0.5
    done
    for pid in "${pids[@]}"; do
        if bmaas_process_running "$pid"; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
    done
    rm -f "$pid_file"
}

start_bmaas_sushy_emulator() {
    local config_file="$1" pid_file="$2" log_file="$3" vmedia_tmp="$4"
    local pid attempt ready=false
    mkdir -p "$vmedia_tmp" || die "Could not create the BMaaS Redfish emulator temp directory"
    chmod 0700 "$vmedia_tmp" || die "Could not restrict the BMaaS Redfish emulator temp directory"
    : >>"$log_file" || die "Could not prepare the BMaaS Redfish emulator log"
    chmod 0600 "$log_file" || die "Could not restrict the BMaaS Redfish emulator log"
    rm -f "$pid_file"
    SUSHY_VMEDIA_TMP="$vmedia_tmp" TMPDIR="$vmedia_tmp" \
        setsid sh -c '
            printf "%s\n" "$$" >"$1"
            shift
            exec "$@"
        ' sh "$pid_file" sushy-emulator --config "$config_file" \
        >>"$log_file" 2>&1 </dev/null 9>&- &
    for ((attempt = 1; attempt <= 20; attempt++)); do
        [[ -s "$pid_file" ]] && break
        sleep 0.1
    done
    [[ -s "$pid_file" ]] || die "Could not record the BMaaS Redfish emulator PID"
    pid="$(cat "$pid_file")"
    chmod 0600 "$pid_file" || die "Could not restrict the BMaaS Redfish emulator PID file"
    for ((attempt = 1; attempt <= 30; attempt++)); do
        if bmaas_sushy_healthy; then
            ready=true
            break
        fi
        if ! bmaas_process_running "$pid"; then
            break
        fi
        sleep 1
    done
    if [[ "$ready" != true ]]; then
        tail -n 80 "$log_file" >&2 || true
        die "BMaaS Redfish emulator did not become reachable at http://${HUB_HOST_ADDRESS}:${SUSHY_PORT}/redfish/v1/"
    fi
}

ensure_bmaas_sushy_emulator() {
    local config_dir="${HOME}/sushy-${MGMT_CLONE_NAME}"
    local config_file="${config_dir}/sushy-emulator.conf"
    local pid_file="${config_dir}/sushy.pid"
    local log_file="${config_dir}/sushy.log"
    local vmedia_tmp="${HOME}/sushy-vmedia-tmp-${MGMT_CLONE_NAME}"
    local bridge_address config_status
    bridge_address="$(ip -o -4 addr show dev "$FABRIC_BRIDGE" 2>/dev/null \
        | awk -v target="${HUB_HOST_ADDRESS}/24" '$4 == target && !found { print $4; found = 1 }')"
    [[ "$bridge_address" == "${HUB_HOST_ADDRESS}/24" ]] \
        || die "Host fabric bridge ${FABRIC_BRIDGE} does not carry the BMaaS BMC address ${HUB_HOST_ADDRESS}/24"
    config_status="$(bmaas_update_sushy_config "$config_file" "$HUB_HOST_ADDRESS" "$SUSHY_PORT")" \
        || die "Could not configure the BMaaS Redfish emulator at ${config_file}"
    mkdir -p "$vmedia_tmp" || die "Could not create the BMaaS Redfish emulator temp directory"
    chmod 0700 "$vmedia_tmp" || die "Could not restrict the BMaaS Redfish emulator temp directory"
    if [[ "$config_status" != unchanged ]] || ! bmaas_sushy_healthy; then
        stop_bmaas_sushy_emulator "$config_file" "$pid_file"
        start_bmaas_sushy_emulator "$config_file" "$pid_file" "$log_file" "$vmedia_tmp"
        info "Started BMaaS Redfish emulator on fabric endpoint ${HUB_HOST_ADDRESS}:${SUSHY_PORT}."
    else
        info "Reusing BMaaS Redfish emulator on fabric endpoint ${HUB_HOST_ADDRESS}:${SUSHY_PORT}."
    fi
}

ensure_bmaas_bmh_bmc() {
    local bmh_name="$1" bmh_namespace="$2"
    local current current_address new_address patch detached=false status ready=false attempt
    current="$(oc get bmh "$bmh_name" -n "$bmh_namespace" -o json)" \
        || die "Could not read BareMetalHost ${bmh_name}"
    if jq -e '(.spec.consumerRef // null) != null' <<<"$current" >/dev/null; then
        die "BareMetalHost ${bmh_name} is already claimed by another consumer"
    fi
    current_address="$(jq -er '.spec.bmc.address' <<<"$current")" \
        || die "Could not read BareMetalHost ${bmh_name} BMC address"
    new_address="$(bmaas_redfish_bmc_address "$current_address")" \
        || die "Could not derive the fabric BMC address for BareMetalHost ${bmh_name} from ${current_address}"
    if [[ "$current_address" != "$new_address" ]]; then
        info "Detaching BareMetalHost ${bmh_name} before moving its BMC endpoint to ${new_address}..."
        oc patch bmh "$bmh_name" -n "$bmh_namespace" --type=merge \
            -p '{"metadata":{"annotations":{"baremetalhost.metal3.io/detached":""}}}' >/dev/null \
            || die "Could not detach BareMetalHost ${bmh_name} before changing its BMC address"
        for ((attempt = 1; attempt <= 30; attempt++)); do
            current="$(oc get bmh "$bmh_name" -n "$bmh_namespace" -o json)" \
                || die "Could not read BareMetalHost ${bmh_name} status"
            if jq -e '.status.operationalStatus == "detached"' <<<"$current" >/dev/null; then
                detached=true
                break
            fi
            sleep 2
        done
        [[ "$detached" == true ]] \
            || die "BareMetalHost ${bmh_name} did not detach before changing its BMC address"
        patch="$(jq -nc --arg address "$new_address" \
            '{spec:{online:true,bmc:{address:$address}}}')" \
            || die "Could not build the BareMetalHost ${bmh_name} BMC patch"
        oc patch bmh "$bmh_name" -n "$bmh_namespace" --type=merge -p "$patch" >/dev/null \
            || die "Could not update BareMetalHost ${bmh_name} to use ${new_address}"
    fi
    patch="$(jq -nc --arg address "$new_address" \
        '{metadata:{annotations:{"baremetalhost.metal3.io/detached":null}},spec:{online:true,bmc:{address:$address}}}')" \
        || die "Could not build the BareMetalHost ${bmh_name} final BMC patch"
    oc patch bmh "$bmh_name" -n "$bmh_namespace" --type=merge -p "$patch" >/dev/null \
        || die "Could not mark BareMetalHost ${bmh_name} online at ${new_address}"
    info "Pointing BareMetalHost ${bmh_name} at its fabric-reachable BMC endpoint ${new_address}..."
    for ((attempt = 1; attempt <= 90; attempt++)); do
        current="$(oc get bmh "$bmh_name" -n "$bmh_namespace" -o json)" \
            || die "Could not read BareMetalHost ${bmh_name} status"
        if jq -e '(.spec.consumerRef // null) != null' <<<"$current" >/dev/null; then
            die "BareMetalHost ${bmh_name} is already claimed by another consumer"
        fi
        if jq -e '
          .spec.online == true
          and .status.operationalStatus == "OK"
          and .status.provisioning.state == "available"
          and ((.status.errorType // "") == "")
        ' <<<"$current" >/dev/null; then
            ready=true
            break
        fi
        sleep 2
    done
    if [[ "$ready" != true ]]; then
        if [[ -n "${current:-}" ]]; then
            jq '{spec:{online:.spec.online,bmc:.spec.bmc},status:{operationalStatus:.status.operationalStatus,errorType:.status.errorType,errorMessage:.status.errorMessage,provisioning:.status.provisioning.state}}' \
                <<<"$current" >&2 || true
        fi
        die "BareMetalHost ${bmh_name} did not become reachable and available at ${new_address}"
    fi
    info "BareMetalHost ${bmh_name} is reachable at ${new_address} and available for allocation."
}

# Prepare one reusable virtual BareMetalHost. Existing extra hosts are left
# untouched; only the selected host is connected to the AgentlessNet fabric.
bmaas_prepare_hosts() {
    local state_file legacy_inventory_file bmh_name bridge host_link switch vm_state
    local fresh=false vm_exists bmh_exists fabric_mac
    local bmh_namespace="${OSAC_BMH_NAMESPACE:-host-inventory}"
    host_link="bmaas-l1"
    bridge="br-bmaas-l1"
    switch="${CONTAINERLAB_PREFIX}-leaf-1"
    state_file="$(bmaas_host_state_file)"
    legacy_inventory_file="${HOME}/virtual-bmh-inventory-${MGMT_CLONE_NAME}.json"
    mkdir -p "$(dirname "$state_file")" || die "Could not create the host state directory"
    chmod 0700 "$(dirname "$state_file")" || die "Could not restrict the host state directory"

    if [[ -f "$state_file" ]]; then
        bmh_name="$(jq -r '.hosts[0].name // empty' "$state_file")"
        [[ -n "$bmh_name" ]] \
            || die "Recorded BMaaS host inventory does not name a host"
        virsh domstate "$bmh_name" >/dev/null 2>&1 \
            || die "Recorded BMaaS host VM ${bmh_name} is missing; inspect the lab before recovery"
        oc get bmh "$bmh_name" -n "$bmh_namespace" >/dev/null 2>&1 \
            || die "Recorded BMaaS host ${bmh_name} is missing; inspect the lab before recovery"
        info "Reusing the recorded BMaaS host ${bmh_name}."
    elif [[ -f "$legacy_inventory_file" ]]; then
        bmh_name="$(jq -r '.hosts[0].name // empty' "$legacy_inventory_file")"
        [[ -n "$bmh_name" ]] \
            || die "Legacy BMaaS host inventory does not name a host"
        virsh dominfo "$bmh_name" >/dev/null 2>&1 \
            || die "Legacy BMaaS host VM ${bmh_name} is missing; inspect the lab before recovery"
        oc get bmh "$bmh_name" -n "$bmh_namespace" >/dev/null 2>&1 \
            || die "Legacy BMaaS host ${bmh_name} is missing; inspect the lab before recovery"
        info "Adopting the recorded legacy BMaaS host ${bmh_name}."
    else
        bmh_name="virtual-bmh-${MGMT_CLONE_NAME}-1"
        vm_exists=false
        bmh_exists=false
        virsh dominfo "$bmh_name" >/dev/null 2>&1 && vm_exists=true
        oc get bmh "$bmh_name" -n "$bmh_namespace" >/dev/null 2>&1 && bmh_exists=true
        if [[ "$vm_exists" == true && "$bmh_exists" == true ]]; then
            info "Adopting the existing BMaaS virtual host ${bmh_name}."
        elif [[ "$vm_exists" == false && "$bmh_exists" == false ]]; then
            fresh=true
        else
            die "Partial BMaaS host state exists for ${bmh_name}; inspect the lab before setup"
        fi
    fi

    local existing_link_details
    if ip link show "$host_link" >/dev/null 2>&1; then
        existing_link_details="$(ip -d link show "$host_link" 2>/dev/null || true)"
        if [[ "$existing_link_details" != *"link-netns ${switch}"* ]]; then
            info "Replacing stale BMaaS host link ${host_link} connected to another switch."
            sudo ip link del "$host_link" \
                || die "Could not remove stale BMaaS host link ${host_link}"
        fi
    fi
    if ! ip link show "$host_link" >/dev/null 2>&1; then
        sudo "$CONTAINERLAB" tools veth create \
            --a-endpoint "${switch}:swp5" \
            --b-endpoint "host:${host_link}" \
            || die "Could not add the dedicated BMaaS host link ${switch}/swp5"
    fi
    bmaas_wire_host_link_to_switch_guest "$switch" swp5
    if ! ip link show "$bridge" >/dev/null 2>&1; then
        sudo ip link add "$bridge" type bridge
    fi
    sudo ip link set "$host_link" master "$bridge"
    sudo ip link set "$bridge" up

    # The CaaS lab must own this fabric port. If another lab's virtual host is
    # still attached to the same bridge, both hosts would share one switch
    # segment and the worker address checks would be meaningless.
    if [[ "${VLAN_E2E_CAAS_LAB:-false}" == true ]]; then
        local attached_others
        attached_others="$(virsh list --all --name | while read -r domain; do
            [[ -n "$domain" ]] || continue
            if virsh domiflist "$domain" 2>/dev/null \
                | awk -v bridge="$bridge" '$3 == bridge { found = 1 } END { exit !found }'; then
                printf '%s\n' "$domain"
            fi
        done | grep -vx "$bmh_name" || true)"
        [[ -z "$attached_others" ]] \
            || die "The CaaS fabric bridge ${bridge} already serves ${attached_others}; tear down the other lab before running the CaaS profile"
    fi

    # Docker sets the host FORWARD policy to DROP and
    # bridge-nf-call-iptables routes bridged IPv4 through it, so the
    # guest's DHCP broadcast (0.0.0.0 to 255.255.255.255) is dropped
    # before it reaches the switch. Allow only this lab bridge's own
    # frames, matched by its switch-side port.
    if [[ "$(sysctl -n net.bridge.bridge-nf-call-iptables 2>/dev/null || printf 0)" == 1 ]]; then
        local direction
        for direction in --physdev-in --physdev-out; do
            sudo iptables -C FORWARD -m physdev --physdev-is-bridged \
                "$direction" "$host_link" -j ACCEPT >/dev/null 2>&1 \
                || sudo iptables -I FORWARD 1 -m physdev --physdev-is-bridged \
                    "$direction" "$host_link" -j ACCEPT >/dev/null \
                || die "Could not allow bridged traffic on ${host_link}"
        done
    fi

    if [[ "$fresh" == true ]]; then
        fabric_mac="${BMAAS_FRESH_HOST_MAC,,}"
        bmaas_create_virtual_bmh "$bmh_name" "$fabric_mac" "$bridge"
    else
        fabric_mac="$(oc get bmh "$bmh_name" -n "$bmh_namespace" \
            -o jsonpath='{.spec.bootMACAddress}' 2>/dev/null | tr 'A-F' 'a-f')" \
            || die "Could not read the boot MAC of BareMetalHost ${bmh_name}"
        [[ "$fabric_mac" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] \
            || die "BareMetalHost ${bmh_name} has no valid bootMACAddress: ${fabric_mac:-unset}"
        bmaas_normalize_host_nic "$bmh_name" "$bmh_namespace" "$bridge"
    fi

    python3 - "$state_file" "$bmh_name" "$fabric_mac" <<'PY'
import json
import os
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
name, mac = sys.argv[2:]
host = {
    "name": name,
    "interface": "data-0",
    "switch": "clab-agentless-net-lab-leaf-1",
    "port": "swp5",
    "fabric_mac": mac,
}
tmp = path.with_suffix(".tmp")
tmp.write_text(json.dumps({"hosts": [host]}, indent=2) + "\n")
tmp.chmod(0o600)
os.replace(tmp, path)
PY

    python3 - "$state_file" "$BMAAS_HOST_PORTS_FILE" <<'PY'
import json
import pathlib
import sys

hosts = json.loads(pathlib.Path(sys.argv[1]).read_text())["hosts"]
ports = {
    host["name"]: {
        host["interface"]: {"switch": host["switch"], "port": host["port"]}
    }
    for host in hosts
}
path = pathlib.Path(sys.argv[2])
path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(json.dumps(ports, indent=2) + "\n")
path.chmod(0o600)
PY
}

bmaas_provisioning_vlan_id() {
    awk '
      /^[[:space:]]*agentless_net_provisioning_network:[[:space:]]*$/ { in_block = 1; next }
      in_block && /^[[:space:]]+vlan_id:[[:space:]]*[0-9]+[[:space:]]*$/ {
        print $2
        exit
      }
      in_block && /^[^[:space:]]/ { exit }
    ' "$CONTAINERLAB_INVENTORY"
}

bmaas_assert_provisioning_path() {
    local switch="$1" port="$2" vlan_id switch_json
    vlan_id="$(bmaas_provisioning_vlan_id)"
    [[ "$vlan_id" =~ ^[0-9]+$ ]] \
        || die "Could not read the provisioning VLAN from ${CONTAINERLAB_INVENTORY}"
    switch_json="$(switch_admin_exec "$switch" bridge -j vlan show dev "$port")" \
        || die "Could not read VLAN state for BMaaS port ${switch}/${port}"
    jq -e --arg port "$port" --argjson vlan "$vlan_id" '
      length == 1
      and .[0].ifname == $port
      and (.[0].vlans | length == 1)
      and (.[0].vlans[0].vlan | tonumber) == $vlan
      and (.[0].vlans[0].flags | index("PVID") != null)
      and (.[0].vlans[0].flags | index("Egress Untagged") != null)
    ' <<<"$switch_json" >/dev/null \
        || die "BMaaS port ${switch}/${port} is not an access port on the provisioning VLAN ${vlan_id}"
    docker exec "$CONTAINERLAB_NET_NODE" sh -c '
      pid="$(cat "$1" 2>/dev/null || true)"
      [ -n "$pid" ] && kill -0 "$pid"
    ' sh "$FABRIC_DNS_PID_FILE" \
        || die "Fabric provisioning DNS/DHCP service is not running on ${CONTAINERLAB_NET_NODE}"
    docker exec "$CONTAINERLAB_NET_NODE" nslookup quay.io "$FABRIC_DNS_SERVER" >/dev/null 2>&1 \
        || die "Fabric provisioning DNS does not resolve the image registry from ${FABRIC_DNS_SERVER}"
    docker exec "$CONTAINERLAB_NET_NODE" sh -c '
      ip route show default dev eth2 | grep -Fq "via "
    ' >/dev/null 2>&1 \
        || die "Fabric provisioning network has no default egress route on eth2"
    [[ -n "$(oc get endpoints baremetal-operator-webhook-service \
        -n openshift-machine-api -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null)" ]] \
        || die "Metal3 BareMetalHost webhook endpoints are not ready for provisioning callbacks"
}

bmaas_register_prepared_host() {
    local state_file bmh_name bmh_namespace bridge switch port fabric_mac
    local vm_state uuid bmc_address bmc_secret bmc_password boot_mac bmh_json state nics
    local -a entries=()
    state_file="$(bmaas_host_state_file)"
    [[ -f "$state_file" ]] || die "No prepared BMaaS host state exists: ${state_file}"
    bmh_name="$(jq -er '.hosts[0].name' "$state_file")" \
        || die "Prepared BMaaS host state does not name a host"
    bridge="br-bmaas-l1"
    switch="$(jq -er '.hosts[0].switch' "$state_file")" \
        || die "Prepared BMaaS host state does not name a switch"
    port="$(jq -er '.hosts[0].port' "$state_file")" \
        || die "Prepared BMaaS host state does not name a port"
    fabric_mac="$(jq -er '.hosts[0].fabric_mac' "$state_file" | tr 'A-F' 'a-f')" \
        || die "Prepared BMaaS host state does not name a NIC MAC"
    bmh_namespace="${OSAC_BMH_NAMESPACE:-host-inventory}"

    mapfile -t entries < <(virsh domiflist "$bmh_name" 2>/dev/null \
        | awk 'NR > 2 && NF >= 5 { print $3 " " $5 }')
    ((${#entries[@]} == 1)) \
        || die "Virtual BMH ${bmh_name} must have exactly one NIC, found ${#entries[@]}"
    [[ "${entries[0],,}" == "${bridge,,} ${fabric_mac}" ]] \
        || die "Virtual BMH ${bmh_name} NIC layout is not one NIC ${fabric_mac} on ${bridge}: ${entries[0]}"

    bmaas_assert_provisioning_path "$switch" "$port"

    bmaas_ensure_vm_storage_pool
    ensure_bmaas_sushy_emulator

    if ! oc get bmh "$bmh_name" -n "$bmh_namespace" >/dev/null 2>&1; then
        uuid="$(virsh domuuid "$bmh_name")" \
            || die "Could not read the UUID of virtual BMH ${bmh_name}"
        bmc_address="redfish-virtualmedia+http://${HUB_HOST_ADDRESS}:${SUSHY_PORT}/redfish/v1/Systems/${uuid}"
        bmc_secret="${bmh_name}-bmc-secret"
        bmc_password="$(python3 -c 'import secrets; print(secrets.token_hex(16))')" \
            || die "Could not generate lab BMC credentials for ${bmh_name}"
        oc apply -f - >/dev/null <<EOF || die "Could not register BareMetalHost ${bmh_name}"
apiVersion: v1
kind: Secret
metadata:
  name: ${bmc_secret}
  namespace: ${bmh_namespace}
type: Opaque
stringData:
  username: admin
  password: ${bmc_password}
---
apiVersion: metal3.io/v1alpha1
kind: BareMetalHost
metadata:
  name: ${bmh_name}
  namespace: ${bmh_namespace}
spec:
  online: true
  bootMACAddress: "${fabric_mac}"
  bootMode: UEFI
  automatedCleaningMode: metadata
  rootDeviceHints:
    deviceName: /dev/vda
  bmc:
    address: "${bmc_address}"
    credentialsName: ${bmc_secret}
EOF
        unset bmc_password
    fi

    boot_mac="$(oc get bmh "$bmh_name" -n "$bmh_namespace" \
        -o jsonpath='{.spec.bootMACAddress}' 2>/dev/null | tr 'A-F' 'a-f')" \
        || die "Could not read the boot MAC of BareMetalHost ${bmh_name}"
    [[ "$boot_mac" == "$fabric_mac" ]] \
        || die "BareMetalHost ${bmh_name} bootMACAddress ${boot_mac} does not match its single NIC ${fabric_mac}"

    oc label bmh "$bmh_name" -n "$bmh_namespace" \
        osac.openshift.io/host-type=default --overwrite >/dev/null
    oc annotate bmh "$bmh_name" -n "$bmh_namespace" \
        "osac.openshift.io/interface-macs={\"data-0\":\"${fabric_mac}\"}" --overwrite >/dev/null
    ensure_bmaas_bmh_bmc "$bmh_name" "$bmh_namespace"

    vm_state="$(virsh domstate "$bmh_name" 2>/dev/null)" \
        || die "Could not inspect virtual BMH ${bmh_name}"
    case "$vm_state" in
        running) ;;
        "shut off")
            virsh start "$bmh_name" >/dev/null \
                || die "Could not start virtual BMH ${bmh_name}"
            ;;
        paused)
            virsh resume "$bmh_name" >/dev/null \
                || die "Could not resume virtual BMH ${bmh_name}"
            ;;
        *) die "Virtual BMH ${bmh_name} is in unsupported state ${vm_state}" ;;
    esac

    local attempt inspect_needed=false
    bmh_json="$(oc get bmh "$bmh_name" -n "$bmh_namespace" -o json)" \
        || die "Could not read BareMetalHost ${bmh_name}"
    nics="$(jq -r '[.status.hardware.nics[]?.mac // empty | ascii_downcase] | unique | join(" ")' <<<"$bmh_json")"
    if [[ "$nics" != "$fabric_mac" ]]; then
        inspect_needed=true
        oc annotate bmh "$bmh_name" -n "$bmh_namespace" \
            inspect.metal3.io= --overwrite >/dev/null \
            || die "Could not request hardware inspection of ${bmh_name}"
    fi
    for ((attempt = 1; attempt <= 180; attempt++)); do
        bmh_json="$(oc get bmh "$bmh_name" -n "$bmh_namespace" -o json 2>/dev/null || true)"
        state="$(jq -r '.status.provisioning.state // ""' <<<"$bmh_json" 2>/dev/null || true)"
        nics="$(jq -r '[.status.hardware.nics[]?.mac // empty | ascii_downcase] | unique | join(" ")' <<<"$bmh_json" 2>/dev/null || true)"
        if [[ "$state" == available && "$nics" == "$fabric_mac" ]]; then
            info "BareMetalHost ${bmh_name} is available with one fabric NIC ${fabric_mac} on the provisioning network."
            return 0
        fi
        sleep 5
    done
    if [[ "$inspect_needed" == true ]]; then
        die "BareMetalHost ${bmh_name} did not converge to available with its single NIC ${fabric_mac} after inspection"
    fi
    die "BareMetalHost ${bmh_name} did not become available with its single NIC ${fabric_mac}"
}

caas_preflight_run_aap_job() {
    local task="$1" extra_vars_file="$2" result_file="$3"
    local route token template job_id
    template="${AAP_PREFIX}-${task//_/-}"
    if ! route="$(oc get route osac-aap -n "$OSAC_NAMESPACE" -o jsonpath='{.spec.host}')"; then
        printf 'ERROR: could not read the AAP Controller route before launching %s\n' "$template" >&2
        return 1
    fi
    if ! token="$(oc exec deployment/osac-operator -n "$OSAC_NAMESPACE" -- \
        sh -c 'printf %s "$OSAC_AAP_TOKEN"' 2>/dev/null)"; then
        printf 'ERROR: could not obtain the AAP API token before launching %s\n' "$template" >&2
        return 1
    fi
    if [[ -z "$route" || -z "$token" ]]; then
        printf 'ERROR: AAP Controller route or API token is unavailable for %s\n' "$template" >&2
        unset token
        return 1
    fi
    if ! AAP_API_ROUTE="https://${route}" AAP_API_TOKEN="$token" \
        AAP_API_CA_FILE="$AAP_API_CA_FILE" \
        python3 "$AAP_JOBS_HELPER" launch \
            --job-template "$template" \
            --extra-vars "$extra_vars_file" \
            --output "$result_file" \
            --project-name "$AAP_PROJECT_NAME" \
            --project-revision "$AAP_PROJECT_EXPECTED_REVISION" \
            --ee-name "$AAP_EXECUTION_ENVIRONMENT_NAME" \
            --ee-image "$AAP_IMAGE" \
            --timeout "$AAP_JOB_TIMEOUT"; then
        unset token
        return 1
    fi
    unset token
    if ! job_id="$(jq -er '.job_id' "$result_file")"; then
        printf 'ERROR: AAP helper returned invalid job metadata for %s\n' "$template" >&2
        return 1
    fi
    info "AAP ${template} completed as job ${job_id} at project revision ${AAP_PROJECT_EXPECTED_REVISION}."
}

caas_preflight_write_probe_state() {
    local state_file="$1" container="$2" link="$3" api_id="$4"
    local attachment_uid="$5" subnet_id="$6" mac="$7" tmp
    tmp="${state_file}.tmp.$$"
    jq -n --arg container "$container" --arg link "$link" --arg api_id "$api_id" \
        --arg attachment_uid "$attachment_uid" --arg subnet_id "$subnet_id" \
        --arg mac "$mac" \
        '{container:$container, link:$link, api_id:$api_id,
          attachment_uid:$attachment_uid, subnet_id:$subnet_id, mac:$mac}' \
        > "$tmp" \
        || return 1
    chmod 0600 "$tmp" || { rm -f "$tmp"; return 1; }
    mv "$tmp" "$state_file"
}

caas_preflight_probe_state_value() {
    local state_file="$1" key="$2"
    jq -er --arg key "$key" '.[$key] // ""' "$state_file"
}

caas_preflight_log() {
    printf '==> %s\n' "$*"
}

caas_preflight_write_udhcpc_hook() {
    local output_file="$1"
    cat >"$output_file" <<'SH'
#!/bin/sh
set -eu
umask 077
interface=eth0
action="${1:-}"
case "$action" in
    deconfig)
        ip address flush dev "$interface" || true
        ip route flush dev "$interface" || true
        ;;
    bound|renew)
        : "${ip:?udhcpc did not provide an address}"
        : "${subnet:?udhcpc did not provide a netmask}"
        prefix="$(printf '%s\n' "$subnet" | awk -F. '
          NF != 4 { exit 1 }
          { bits = 0; for (i = 1; i <= 4; i++) {
              octet = $i + 0
              if (octet < 0 || octet > 255) exit 1
              while (octet > 0) { bits += octet % 2; octet = int(octet / 2) }
            }
            print bits
          }')"
        ip address flush dev "$interface"
        ip address add "$ip/$prefix" dev "$interface"
        if [ -n "${router:-}" ]; then
            gateway="${router%% *}"
            ip route replace default via "$gateway" dev "$interface"
        fi
        mkdir -p /run/osac-dhcp
        lease_file=/run/osac-dhcp/lease.json
        mac="$(cat "/sys/class/net/$interface/address")"
        printf '{"address":"%s","netmask":"%s","router":"%s","dns":"%s","mac":"%s"}\n' \
            "$ip" "$subnet" "${router:-}" "${dns:-}" "$mac" > "${lease_file}.tmp"
        mv "${lease_file}.tmp" "$lease_file"
        ;;
    *)
        exit 0
        ;;
esac
SH
    chmod 0700 "$output_file"
}

caas_preflight_write_resolv_conf() {
    local output_file="$1" dns_server="$2"
    mkdir -p "$(dirname "$output_file")" || return 1
    printf 'nameserver %s\noptions timeout:2 attempts:1\n' "$dns_server" >"$output_file" \
        || return 1
    chmod 0600 "$output_file"
}

caas_preflight_prepare_ingress_ca() {
    local output_file="$1"
    oc get configmap default-ingress-cert -n openshift-config-managed -o json \
        | jq -er '.data["ca-bundle.crt"] | select(type == "string" and length > 0)' \
            >"$output_file" \
        || return 1
    chmod 0600 "$output_file"
}

caas_preflight_default_subnet_id() {
    local subnets
    subnets="$("$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" \
        get subnets -o json)" || return 1
    jq -s -r '
      (if length == 1 and (.[0] | type) == "array" then .[0] else . end)
      | map(select((.spec.virtual_network.name // .spec.virtualNetwork.name // "") == "default"))
      | if length != 1 then
          error("expected exactly one Subnet in the default VirtualNetwork")
        else .[0].id end' <<<"$subnets"
}

caas_preflight_subnet_input_json() {
    local subnet_id="$1" subnet_cr
    subnet_cr="$(subnet_cr_json "$subnet_id" "")" || return 1
    jq -ce '
      .status.taskInput as $input
      | if ($input | type) != "object" then
          error("Subnet has no stored taskInput snapshot")
        else $input end' <<<"$subnet_cr"
}

caas_preflight_virtual_network_id() {
    local subnet_id="$1"
    caas_preflight_subnet_input_json "$subnet_id" \
        | jq -er '.virtual_network.id | select(type == "string" and length > 0)'
}

caas_preflight_nat_gateway_external_ip() {
    local virtual_network_id="$1" json
    json="$(oc get natgateways -n "$NETWORKING_NAMESPACE" -o json)" || return 1
    jq -er --arg vn "$virtual_network_id" '
      [.items[]? | select(.spec.virtualNetwork == $vn)]
      | if length != 1 then
          error("expected exactly one NATGateway for VirtualNetwork " + $vn)
        else .[0] end
      | select(([.status.conditions[]? | select(.type == "Ready" and .status == "True")] | length) > 0)
      | .status.taskInput.external_ip.address
      | select(type == "string" and test("^[0-9.]+$"))' <<<"$json"
}

caas_preflight_tenant_host_interface() {
    local virtual_network_id="$1" interface
    interface="$(docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
        "$AGENTLESS_NET_STATE_FILE" "$virtual_network_id" <<'PY'
import pathlib
import re
import sqlite3
import sys

path, uid = sys.argv[1:]
if not pathlib.Path(path).exists():
    raise SystemExit("AgentlessNet state database is missing")
connection = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=30)
try:
    row = connection.execute(
        "SELECT host_interface FROM virtual_networks WHERE uid = ?", (uid,)
    ).fetchone()
finally:
    connection.close()
if row is None:
    raise SystemExit(f"VirtualNetwork {uid} is absent from AgentlessNet state")
interface = str(row[0] or "")
if not re.fullmatch(r"osacvn[a-zA-Z0-9_.-]+", interface):
    raise SystemExit(f"VirtualNetwork {uid} has an invalid host interface: {interface!r}")
print(interface)
PY
)" || return 1
    [[ -n "$interface" ]] || return 1
    docker exec "$CONTAINERLAB_NET_NODE" ip link show dev "$interface" >/dev/null 2>&1 \
        || return 1
    printf '%s\n' "$interface"
}

caas_preflight_tenant_dhcp_identity() {
    local subnet_id="$1"
    docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
        "$AGENTLESS_NET_STATE_FILE" "$subnet_id" <<'PY'
import pathlib
import re
import sqlite3
import sys

path, uid = sys.argv[1:]
if not pathlib.Path(path).exists():
    raise SystemExit("AgentlessNet state database is missing")
connection = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=30)
try:
    row = connection.execute(
        "SELECT virtual_network_uid, vlan_interface FROM subnets WHERE uid = ?",
        (uid,),
    ).fetchone()
finally:
    connection.close()
if row is None:
    raise SystemExit(f"Subnet {uid} is absent from AgentlessNet state")
virtual_network_uid = str(row[0] or "")
vlan_interface = str(row[1] or "")
if not re.fullmatch(r"[A-Za-z0-9._-]+", virtual_network_uid):
    raise SystemExit("Subnet VirtualNetwork UID is invalid")
if not re.fullmatch(r"[A-Za-z0-9_.:-]+", vlan_interface):
    raise SystemExit("Subnet VLAN interface is invalid")
print(virtual_network_uid)
print(vlan_interface)
PY
}

caas_preflight_ensure_tenant_dhcp_dns() {
    local subnet_id="$1" dns_server="${2:-$FABRIC_DNS_SERVER}"
    local identity vn_uid vlan_interface config_path program desired_line changed attempt
    [[ -n "$subnet_id" ]] || return 1
    [[ "$dns_server" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    identity="$(caas_preflight_tenant_dhcp_identity "$subnet_id")" || return 1
    vn_uid="$(sed -n '1p' <<<"$identity")"
    vlan_interface="$(sed -n '2p' <<<"$identity")"
    [[ -n "$vn_uid" && -n "$vlan_interface" ]] || return 1
    config_path="${CAAS_TENANT_DHCP_CONFIG_ROOT}/${vn_uid}/dnsmasq.conf"
    program="agentless-dhcp-${vn_uid}"
    desired_line="dhcp-option=tag:${vlan_interface},option:dns-server,${dns_server}"
    # AgentlessNet renders the Subnet DHCP configuration without option 6, so
    # guests receive no resolver. Advertise the tenant resolver address in the
    # lab and reassert it after provider rewrites (probe/worker attachments).
    changed="$(docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
        "$config_path" "$desired_line" <<'PY'
import os
import pathlib
import stat
import subprocess
import sys
import tempfile

path = pathlib.Path(sys.argv[1])
line = sys.argv[2]
try:
    info = path.lstat()
except FileNotFoundError:
    raise SystemExit(f"AgentlessNet DHCP configuration {path} is missing")
if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid():
    raise SystemExit("AgentlessNet DHCP configuration has unsafe type or owner")
try:
    original = path.read_bytes()
    content = original.decode("ascii")
except (OSError, UnicodeDecodeError) as error:
    raise SystemExit(f"could not read AgentlessNet DHCP configuration: {error}")
if line in content.splitlines():
    print("unchanged")
    raise SystemExit(0)
if content and not content.endswith("\n"):
    content += "\n"
content += line + "\n"
fd, temporary = tempfile.mkstemp(prefix=f".{path.name}.caas-dns.", dir=path.parent)
try:
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="ascii") as stream:
        stream.write(content)
        stream.flush()
        os.fsync(stream.fileno())
    subprocess.run(
        ["dnsmasq", "--test", f"--conf-file={temporary}"],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if path.read_bytes() != original:
        raise SystemExit("AgentlessNet DHCP configuration changed while updating")
    os.replace(temporary, path)
except Exception:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
    raise
print("changed")
PY
)" || return 1
    case "$changed" in
        unchanged)
            if ! docker exec "$CONTAINERLAB_NET_NODE" supervisorctl \
                    -c /etc/agentless-net/supervisord.conf status "$program" \
                    2>/dev/null | grep -Fq ' RUNNING '; then
                docker exec "$CONTAINERLAB_NET_NODE" supervisorctl \
                    -c /etc/agentless-net/supervisord.conf start "$program" \
                    >/dev/null 2>&1 || true
            fi
            ;;
        changed)
            if ! docker exec "$CONTAINERLAB_NET_NODE" supervisorctl \
                    -c /etc/agentless-net/supervisord.conf restart "$program" \
                    >/dev/null 2>&1; then
                docker exec "$CONTAINERLAB_NET_NODE" supervisorctl \
                    -c /etc/agentless-net/supervisord.conf start "$program" \
                    >/dev/null 2>&1 || return 1
            fi
            ;;
        *)
            return 1
            ;;
    esac
    for ((attempt = 1; attempt <= 20; attempt++)); do
        if docker exec "$CONTAINERLAB_NET_NODE" supervisorctl \
                -c /etc/agentless-net/supervisord.conf status "$program" \
                2>/dev/null | grep -Fq ' RUNNING ' \
            && docker exec "$CONTAINERLAB_NET_NODE" grep -Fxq -- \
                "$desired_line" "$config_path" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.25
    done
    return 1
}

caas_preflight_ensure_hub_external_ip_hairpin() {
    local external_ip="$1" target_ip="$2"
    local hub_primary="${HUB_PRIMARY_ADDRESS:-}"
    local -a hub_sources=("$FABRIC_HUB_ADDRESS")
    [[ -n "$external_ip" && -n "$target_ip" ]] || return 1
    [[ -z "$hub_primary" || "$hub_primary" == "$FABRIC_HUB_ADDRESS" ]] \
        || hub_sources+=("$hub_primary")
    docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
        "$external_ip" "$target_ip" "$FABRIC_NETNODE_ADDRESS" "${hub_sources[@]}" <<'PY' || return 1
import ipaddress
import shlex
import subprocess
import sys

external_ip, target_ip, snat_source, *hub_sources = sys.argv[1:]
for value in (external_ip, target_ip, snat_source, *hub_sources):
    if str(ipaddress.IPv4Address(value)) != value:
        raise SystemExit(f"invalid IPv4 address: {value}")
if not hub_sources:
    raise SystemExit("no hub source address supplied")
marker = "osac-caas-hub-eip-hairpin"
desired = []
for source in hub_sources:
    desired.append([
        "PREROUTING",
        "-i", "eth1",
        "-s", f"{source}/32",
        "-d", f"{external_ip}/32",
        "-m", "comment", "--comment", marker,
        "-j", "DNAT", "--to-destination", target_ip,
    ])
    desired.append([
        "POSTROUTING",
        "-s", f"{source}/32",
        "-d", f"{target_ip}/32",
        "-m", "comment", "--comment", marker,
        "-j", "SNAT", "--to-source", snat_source,
    ])

def iptables(*arguments):
    return subprocess.run(
        ["iptables", "-t", "nat", *arguments],
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )

def existing_rules(chain):
    result = iptables("-S", chain)
    if result.returncode != 0:
        raise SystemExit(result.stderr.strip() or f"iptables -S {chain} failed")
    rules = []
    for line in result.stdout.splitlines():
        fields = shlex.split(line)
        if fields[:2] == ["-A", chain] and marker in fields:
            rules.append(fields[2:])
    return rules

existing_count = len(existing_rules("PREROUTING")) + len(existing_rules("POSTROUTING"))
all_present = True
for rule in desired:
    chain, *arguments = rule
    if iptables("-C", chain, *arguments).returncode != 0:
        all_present = False
if all_present and existing_count == len(desired):
    raise SystemExit(0)
for chain in ("PREROUTING", "POSTROUTING"):
    for arguments in existing_rules(chain):
        result = iptables("-D", chain, *arguments)
        if result.returncode != 0:
            raise SystemExit(result.stderr.strip() or f"could not delete {chain} rule")
for rule in desired:
    chain, *arguments = rule
    result = iptables("-I", chain, "1", *arguments)
    if result.returncode != 0:
        raise SystemExit(result.stderr.strip() or f"could not insert {chain} rule")
PY
}

caas_preflight_ensure_hub_ipv4_forwarding() {
    local node output state
    node="$(oc get nodes -o json | jq -er '
      [.items[]
       | select(any(.status.conditions[]?;
           .type == "Ready" and .status == "True"))
       | .metadata.name]
      | if length == 1 then .[0] else empty end')" || {
        printf 'ERROR: could not identify the single Ready hub node\n' >&2
        return 1
    }
    output="$(oc debug "node/${node}" -- chroot /host sh -c '
      value="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || cat /proc/sys/net/ipv4/ip_forward)"
      case "$value" in
        1) changed=0 ;;
        0)
          sysctl -w net.ipv4.ip_forward=1 >/dev/null || exit 1
          value="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || cat /proc/sys/net/ipv4/ip_forward)"
          changed=1
          ;;
        *) exit 1 ;;
      esac
      [[ "$value" == 1 ]] || exit 1
      printf "OSAC-HUB-IPV4-FORWARDING=%s CHANGED=%s\n" "$value" "$changed"
    ' 2>/dev/null)" || {
        printf 'ERROR: could not inspect or enable IPv4 forwarding on hub node %s\n' "$node" >&2
        return 1
    }
    state="$(sed -n 's/^OSAC-HUB-IPV4-FORWARDING=\([01]\) CHANGED=\([01]\)$/\1 \2/p' <<<"$output" | tail -n 1)"
    if [[ "$state" != "1 0" && "$state" != "1 1" ]]; then
        printf 'ERROR: hub node %s IPv4 forwarding did not converge\n' "$node" >&2
        return 1
    fi
    if [[ "$state" == "1 1" ]]; then
        info "Enabled IPv4 forwarding on hub node ${node}."
    else
        info "Reusing hub node ${node} with IPv4 forwarding enabled."
    fi
}

caas_preflight_tenant_namespace() {
    local virtual_network_id="$1" namespace
    namespace="$(docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
        "$AGENTLESS_NET_STATE_FILE" "$virtual_network_id" <<'PY'
import pathlib
import re
import sqlite3
import sys

path, uid = sys.argv[1:]
if not pathlib.Path(path).exists():
    raise SystemExit("AgentlessNet state database is missing")
connection = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=30)
try:
    row = connection.execute(
        "SELECT namespace_name FROM virtual_networks WHERE uid = ?", (uid,)
    ).fetchone()
finally:
    connection.close()
if row is None:
    raise SystemExit(f"VirtualNetwork {uid} is absent from AgentlessNet state")
namespace = str(row[0] or "")
if not re.fullmatch(r"[A-Za-z0-9_.-]+", namespace):
    raise SystemExit(f"VirtualNetwork {uid} has an invalid namespace name")
print(namespace)
PY
)" || return 1
    [[ -n "$namespace" ]] || return 1
    docker exec "$CONTAINERLAB_NET_NODE" ip netns list 2>/dev/null \
        | awk '{print $1}' | grep -Fxq -- "$namespace" || return 1
    printf '%s\n' "$namespace"
}

caas_preflight_ensure_tenant_ingress_hairpin() {
    local subnet_id="$1" target_ip="$2" gateway_ip="$3" subnet_cidr="$4"
    local identity vn_uid vlan_interface namespace
    identity="$(caas_preflight_tenant_dhcp_identity "$subnet_id")" || return 1
    vn_uid="$(sed -n '1p' <<<"$identity")"
    vlan_interface="$(sed -n '2p' <<<"$identity")"
    [[ -n "$vn_uid" && -n "$vlan_interface" ]] || return 1
    namespace="$(caas_preflight_tenant_namespace "$vn_uid")" || return 1
    docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
        "$namespace" "$target_ip" "$gateway_ip" "$subnet_cidr" "$vlan_interface" <<'PY' || return 1
import ipaddress
import shlex
import subprocess
import sys

namespace, target_ip, gateway_ip, subnet_cidr, vlan_interface = sys.argv[1:]
if str(ipaddress.IPv4Address(target_ip)) != target_ip:
    raise SystemExit(f"invalid ingress target address: {target_ip}")
if str(ipaddress.IPv4Address(gateway_ip)) != gateway_ip:
    raise SystemExit(f"invalid Subnet gateway address: {gateway_ip}")
if str(ipaddress.ip_network(subnet_cidr, strict=True)) != subnet_cidr:
    raise SystemExit(f"invalid Subnet CIDR: {subnet_cidr}")
marker = "osac-caas-tenant-ingress-hairpin"
desired = [
    "-s", subnet_cidr,
    "-d", f"{target_ip}/32",
    "-o", vlan_interface,
    "-m", "comment", "--comment", marker,
    "-j", "SNAT", "--to-source", gateway_ip,
]

def iptables(*arguments):
    return subprocess.run(
        ["ip", "netns", "exec", namespace, "iptables", "-t", "nat", *arguments],
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )

def existing_rules():
    result = iptables("-S", "POSTROUTING")
    if result.returncode != 0:
        raise SystemExit(result.stderr.strip() or "iptables -S POSTROUTING failed")
    rules = []
    for line in result.stdout.splitlines():
        fields = shlex.split(line)
        if fields[:2] == ["-A", "POSTROUTING"] and marker in fields:
            rules.append(fields[2:])
    return rules

existing = existing_rules()
if len(existing) == 1 and iptables("-C", "POSTROUTING", *desired).returncode == 0:
    raise SystemExit(0)
for rule in existing:
    result = iptables("-D", "POSTROUTING", *rule)
    if result.returncode != 0:
        raise SystemExit(result.stderr.strip() or "could not delete ingress hairpin rule")
result = iptables("-I", "POSTROUTING", "1", *desired)
if result.returncode != 0:
    raise SystemExit(result.stderr.strip() or "could not insert ingress hairpin rule")
PY
}

caas_preflight_ensure_hub_ingress_hairpin() {
    local external_ip="$1" host_interface="$2"
    local hub_primary="${HUB_PRIMARY_ADDRESS:-}"
    local router_node="${CAAS_PROBE_NODE_ADDRESS:-192.0.2.1}"
    local router_client="${CAAS_PROBE_CLIENT_ADDRESS:-192.0.2.2}"
    local router_interface="${CAAS_PROBE_CLIENT_INTERFACE:-eth1}"
    local uplink_interface="${CAAS_PROBE_UPLINK_INTERFACE:-eth2}"
    local hub_source
    local -a hub_sources=("$FABRIC_HUB_ADDRESS")
    [[ -n "$external_ip" && -n "$host_interface" ]] || return 1
    [[ -z "$hub_primary" || "$hub_primary" == "$FABRIC_HUB_ADDRESS" ]] \
        || hub_sources+=("$hub_primary")
    for hub_source in "${hub_sources[@]}"; do
        docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" ip route replace \
            "${hub_source}/32" via "$router_node" dev "$router_interface" \
            >/dev/null 2>&1 || return 1
    done
    docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
        "$external_ip" "$host_interface" "$router_client" "$uplink_interface" \
        "${hub_sources[@]}" <<'PY' || return 1
import ipaddress
import re
import shlex
import subprocess
import sys

external_ip, host_interface, router_gateway, uplink_interface, *hub_sources = sys.argv[1:]
for value in (external_ip, router_gateway, *hub_sources):
    if str(ipaddress.IPv4Address(value)) != value:
        raise SystemExit(f"invalid IPv4 address: {value}")
if not hub_sources:
    raise SystemExit("no hub source address supplied")
if not re.fullmatch(r"[A-Za-z0-9_.:-]+", host_interface):
    raise SystemExit("invalid VirtualNetwork host interface")
if not re.fullmatch(r"[A-Za-z0-9_.:-]+", uplink_interface):
    raise SystemExit("invalid ExternalIP uplink interface")
nat_marker = "osac-caas-hub-ingress-bypass"
desired_nat = []
for source in hub_sources:
    desired_nat.append([
        "-s", f"{source}/32",
        "-d", f"{external_ip}/32",
        "-o", uplink_interface,
        "-m", "comment", "--comment", nat_marker,
        "-j", "ACCEPT",
    ])

def iptables(*arguments):
    return subprocess.run(
        ["iptables", "-t", "nat", *arguments],
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )

def ip(*arguments):
    return subprocess.run(
        ["ip", *arguments],
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )

def existing_nat_bypass():
    result = iptables("-S", "POSTROUTING")
    if result.returncode != 0:
        raise SystemExit(result.stderr.strip() or "iptables -S POSTROUTING failed")
    rules = []
    for line in result.stdout.splitlines():
        fields = shlex.split(line)
        if fields[:2] == ["-A", "POSTROUTING"] and nat_marker in fields:
            rules.append(fields[2:])
    return rules

existing = existing_nat_bypass()
if not (
    len(existing) == len(desired_nat)
    and all(
        iptables("-C", "POSTROUTING", *rule).returncode == 0
        for rule in desired_nat
    )
):
    for rule in existing:
        result = iptables("-D", "POSTROUTING", *rule)
        if result.returncode != 0:
            raise SystemExit(result.stderr.strip() or "could not delete ingress NAT bypass")
    for rule in desired_nat:
        result = iptables("-I", "POSTROUTING", "1", *rule)
        if result.returncode != 0:
            raise SystemExit(result.stderr.strip() or "could not insert ingress NAT bypass")

route_table = "189"

def normalize_address(value):
    return value[:-3] if value.endswith("/32") else value

def rule_tokens(line):
    fields = line.split()
    if not fields or not fields[0].endswith(":"):
        return None, None
    pref = fields[0][:-1]
    attributes = {}
    index = 1
    while index + 1 < len(fields):
        attributes[fields[index]] = fields[index + 1]
        index += 2
    if "from" in attributes:
        attributes["from"] = normalize_address(attributes["from"])
    if "to" in attributes:
        attributes["to"] = normalize_address(attributes["to"])
    return pref, attributes

desired_rules = {}
for index, source in enumerate(hub_sources):
    desired_rules[str(1890 + index)] = {
        "from": source,
        "to": external_ip,
        "iif": "eth1",
        "lookup": route_table,
    }
desired_rules[str(1890 + len(hub_sources))] = {
    "from": external_ip,
    "iif": host_interface,
    "lookup": route_table,
}

shown = ip("rule", "show")
if shown.returncode != 0:
    raise SystemExit(shown.stderr.strip() or "ip rule show failed")
actual_rules = {}
for line in shown.stdout.splitlines():
    pref, attributes = rule_tokens(line)
    if pref is not None and pref.isdigit() and 1890 <= int(pref) < 1900:
        actual_rules[pref] = attributes
shown_route = ip("route", "show", "table", route_table)
route_present = False
if shown_route.returncode == 0:
    route_present = any(
        line.strip() == f"default via {router_gateway} dev {uplink_interface}"
        for line in shown_route.stdout.splitlines()
    )
if actual_rules != desired_rules or not route_present:
    for pref in range(1890, 1900):
        for _ in range(32):
            current = ip("rule", "show")
            if current.returncode != 0:
                raise SystemExit(current.stderr.strip() or "ip rule show failed")
            if not any(
                line.startswith(f"{pref}:") for line in current.stdout.splitlines()
            ):
                break
            deleted = ip("rule", "del", "pref", str(pref))
            if deleted.returncode != 0:
                raise SystemExit(deleted.stderr.strip() or f"could not delete ip rule {pref}")
        else:
            raise SystemExit(f"could not clear ip rule priority {pref}")
    result = ip(
        "route", "replace", "default", "via", router_gateway,
        "dev", uplink_interface, "table", route_table,
    )
    if result.returncode != 0:
        raise SystemExit(result.stderr.strip() or "could not install ingress policy route")
    for index, source in enumerate(hub_sources):
        outbound_pref = 1890 + index
        added = ip(
            "rule", "add", "pref", str(outbound_pref),
            "iif", "eth1", "from", f"{source}/32", "to", f"{external_ip}/32",
            "lookup", route_table,
        )
        if added.returncode != 0:
            raise SystemExit(added.stderr.strip() or "could not add outbound ingress policy rule")
    inbound_pref = 1890 + len(hub_sources)
    added = ip(
        "rule", "add", "pref", str(inbound_pref),
        "iif", host_interface, "from", f"{external_ip}/32",
        "lookup", route_table,
    )
    if added.returncode != 0:
        raise SystemExit(added.stderr.strip() or "could not add return ingress policy rule")
PY
}

caas_preflight_ensure_host_client_snat() {
    local pool_cidr="$1"
    local router_source="${CAAS_PROBE_CLIENT_ADDRESS:-192.0.2.2}"
    local router_interface="${CAAS_PROBE_CLIENT_INTERFACE:-eth1}"
    local router_pid
    python3 - "$LAB_EDGE_SUBNET" "$pool_cidr" "$router_source" <<'PY' || return 1
import ipaddress
import sys

edge_subnet, pool_cidr, router_source = sys.argv[1:]
if str(ipaddress.IPv4Network(edge_subnet, strict=True)) != edge_subnet:
    raise SystemExit(f"invalid lab-edge subnet: {edge_subnet}")
if str(ipaddress.IPv4Network(pool_cidr, strict=True)) != pool_cidr:
    raise SystemExit(f"invalid ExternalIPPool CIDR: {pool_cidr}")
if str(ipaddress.IPv4Address(router_source)) != router_source:
    raise SystemExit(f"invalid upstream router source address: {router_source}")
PY
    router_pid="$(docker inspect -f '{{.State.Pid}}' "$CONTAINERLAB_UPSTREAM_ROUTER")" \
        || return 1
    [[ "$router_pid" =~ ^[1-9][0-9]*$ ]] || return 1
    if ! sudo nsenter -t "$router_pid" -n iptables -t nat -C POSTROUTING \
        -s "$LAB_EDGE_SUBNET" -d "$pool_cidr" -o "$router_interface" \
        -m comment --comment osac-caas-host-client-snat \
        -j SNAT --to-source "$router_source" >/dev/null 2>&1; then
        sudo nsenter -t "$router_pid" -n iptables -t nat -I POSTROUTING 1 \
            -s "$LAB_EDGE_SUBNET" -d "$pool_cidr" -o "$router_interface" \
            -m comment --comment osac-caas-host-client-snat \
            -j SNAT --to-source "$router_source" || return 1
    fi
}

caas_preflight_ensure_tenant_api_proxy() {
    local target_host="$1" target_port="${2:-6443}"
    local listen_host="$FABRIC_NETNODE_ADDRESS"
    local listen_port="$CAAS_TENANT_API_PROXY_PORT"
    local script="$CAAS_TENANT_API_PROXY_SCRIPT"
    local config="$CAAS_TENANT_API_PROXY_CONFIG"
    local pid_file="$CAAS_TENANT_API_PROXY_PID_FILE"
    local desired existing pid changed=false attempt
    python3 - "$listen_host" "$listen_port" "$target_host" "$target_port" <<'PY' || return 1
import ipaddress
import sys

listen_host, listen_port, target_host, target_port = sys.argv[1:]
for value in (listen_host, target_host):
    if str(ipaddress.IPv4Address(value)) != value:
        raise SystemExit(f"invalid API proxy address: {value}")
for value in (listen_port, target_port):
    if not value.isdigit() or not 1 <= int(value) <= 65535:
        raise SystemExit(f"invalid API proxy port: {value}")
PY
    docker exec -i "$CONTAINERLAB_NET_NODE" sh -c '
set -eu
script="$1"
candidate="${script}.tmp.$$"
trap "rm -f \"$candidate\"" EXIT
cat >"$candidate"
chmod 0700 "$candidate"
mv "$candidate" "$script"
' sh "$script" <<'PROXY'
#!/usr/bin/env python3
import argparse
import os
import pathlib
import signal
import socket
import threading


def relay(source, destination):
    try:
        while True:
            data = source.recv(65536)
            if not data:
                return
            destination.sendall(data)
    except OSError:
        pass
    finally:
        for endpoint in (source, destination):
            try:
                endpoint.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                endpoint.close()
            except OSError:
                pass


def handle(client, target):
    try:
        upstream = socket.create_connection(target, timeout=5)
    except OSError:
        client.close()
        return
    upstream.settimeout(None)
    client.settimeout(None)
    threading.Thread(target=relay, args=(client, upstream), daemon=True).start()
    threading.Thread(target=relay, args=(upstream, client), daemon=True).start()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--listen-host", required=True)
    parser.add_argument("--listen-port", type=int, required=True)
    parser.add_argument("--target-host", required=True)
    parser.add_argument("--target-port", type=int, required=True)
    parser.add_argument("--pidfile", required=True)
    config = parser.parse_args()
    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind((config.listen_host, config.listen_port))
    listener.listen(128)
    pid_path = pathlib.Path(config.pidfile)
    pid_path.parent.mkdir(parents=True, exist_ok=True)
    temporary = pid_path.with_name(pid_path.name + ".tmp")
    temporary.write_text(f"{os.getpid()}\n")
    temporary.chmod(0o600)
    os.replace(temporary, pid_path)
    stopping = threading.Event()

    def stop(_signum, _frame):
        stopping.set()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    listener.settimeout(0.5)
    try:
        while not stopping.is_set():
            try:
                client, _address = listener.accept()
            except socket.timeout:
                continue
            threading.Thread(
                target=handle,
                args=(client, (config.target_host, config.target_port)),
                daemon=True,
            ).start()
    finally:
        listener.close()
        try:
            pid_path.unlink()
        except FileNotFoundError:
            pass


if __name__ == "__main__":
    main()
PROXY
    desired="$(jq -cn --arg listen_host "$listen_host" \
        --argjson listen_port "$listen_port" \
        --arg target_host "$target_host" \
        --argjson target_port "$target_port" \
        '{listen_host:$listen_host,listen_port:$listen_port,
          target_host:$target_host,target_port:$target_port}')" || return 1
    existing="$(docker exec "$CONTAINERLAB_NET_NODE" cat "$config" 2>/dev/null || true)"
    pid="$(docker exec "$CONTAINERLAB_NET_NODE" cat "$pid_file" 2>/dev/null || true)"
    if [[ "$existing" == "$desired" && "$pid" =~ ^[1-9][0-9]*$ ]] \
        && docker exec "$CONTAINERLAB_NET_NODE" sh -c '
            kill -0 "$1" 2>/dev/null || exit 1
            cmdline="$(tr "\0" " " <"/proc/$1/cmdline" 2>/dev/null || true)"
            case "$cmdline" in *caas-tenant-api-proxy.py*) exit 0 ;; esac
            exit 1
        ' sh "$pid"; then
        return 0
    fi
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
        docker exec "$CONTAINERLAB_NET_NODE" kill -TERM "$pid" >/dev/null 2>&1 || true
        for ((attempt = 1; attempt <= 20; attempt++)); do
            docker exec "$CONTAINERLAB_NET_NODE" kill -0 "$pid" >/dev/null 2>&1 || {
                changed=true
                break
            }
            sleep 0.25
        done
        if [[ "$changed" == false ]]; then
            docker exec "$CONTAINERLAB_NET_NODE" kill -KILL "$pid" >/dev/null 2>&1 || true
        fi
    fi
    printf '%s\n' "$desired" | docker exec -i "$CONTAINERLAB_NET_NODE" sh -c '
      set -eu
      umask 077
      cat >"$1.tmp"
      mv "$1.tmp" "$1"
    ' sh "$config" || return 1
    docker exec "$CONTAINERLAB_NET_NODE" rm -f "$pid_file" >/dev/null 2>&1 || true
    docker exec -d "$CONTAINERLAB_NET_NODE" python3 "$script" \
        --listen-host "$listen_host" --listen-port "$listen_port" \
        --target-host "$target_host" --target-port "$target_port" \
        --pidfile "$pid_file" >/dev/null 2>&1 || return 1
    for ((attempt = 1; attempt <= 30; attempt++)); do
        if docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
            "$pid_file" "$listen_host" "$listen_port" <<'PY' >/dev/null 2>&1
import pathlib
import socket
import sys

pid_file, host, port = sys.argv[1:]
pid = int(pathlib.Path(pid_file).read_text().strip())
import os
os.kill(pid, 0)
connection = socket.create_connection((host, int(port)), timeout=1)
connection.close()
PY
        then
            return 0
        fi
        sleep 0.2
    done
    return 1
}

caas_preflight_ensure_tenant_api_dnat() {
    local subnet_id="$1" api_ip="$2" api_port="${3:-6443}"
    local proxy_host="$FABRIC_NETNODE_ADDRESS"
    local proxy_port="$CAAS_TENANT_API_PROXY_PORT"
    local identity vn_uid namespace
    identity="$(caas_preflight_tenant_dhcp_identity "$subnet_id")" || return 1
    vn_uid="$(sed -n '1p' <<<"$identity")"
    [[ -n "$vn_uid" ]] || return 1
    namespace="$(caas_preflight_tenant_namespace "$vn_uid")" || return 1
    docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
        "$namespace" "$api_ip" "$api_port" "$proxy_host" "$proxy_port" <<'PY' || return 1
import ipaddress
import shlex
import subprocess
import sys

namespace, api_ip, api_port, proxy_host, proxy_port = sys.argv[1:]
if str(ipaddress.IPv4Address(api_ip)) != api_ip:
    raise SystemExit(f"invalid API ExternalIP: {api_ip}")
if str(ipaddress.IPv4Address(proxy_host)) != proxy_host:
    raise SystemExit(f"invalid API proxy address: {proxy_host}")
for value in (api_port, proxy_port):
    if not value.isdigit() or not 1 <= int(value) <= 65535:
        raise SystemExit(f"invalid API proxy port: {value}")
marker = "osac-caas-tenant-api-proxy"
desired = [
    "-d", f"{api_ip}/32", "-p", "tcp", "--dport", api_port,
    "-m", "comment", "--comment", marker,
    "-j", "DNAT", "--to-destination", f"{proxy_host}:{proxy_port}",
]

def iptables(*arguments):
    return subprocess.run(
        ["ip", "netns", "exec", namespace, "iptables", "-t", "nat", *arguments],
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )

def existing_rules():
    result = iptables("-S", "PREROUTING")
    if result.returncode != 0:
        raise SystemExit(result.stderr.strip() or "iptables -S PREROUTING failed")
    rules = []
    for line in result.stdout.splitlines():
        fields = shlex.split(line)
        if fields[:2] == ["-A", "PREROUTING"] and marker in fields:
            rules.append(fields[2:])
    return rules

existing = existing_rules()
if len(existing) == 1 and iptables("-C", "PREROUTING", *desired).returncode == 0:
    raise SystemExit(0)
for rule in existing:
    result = iptables("-D", "PREROUTING", *rule)
    if result.returncode != 0:
        raise SystemExit(result.stderr.strip() or "could not delete API DNAT rule")
result = iptables("-I", "PREROUTING", "1", *desired)
if result.returncode != 0:
    raise SystemExit(result.stderr.strip() or "could not insert API DNAT rule")
PY
}

caas_preflight_ensure_tenant_dns_record() {
    local host="$1" address="$2"
    local config_path="/etc/agentless-net/caas-tenant-dnsmasq.conf"
    local pid_file="/run/osac-caas-tenant-dnsmasq.pid"
    local changed attempt
    changed="$(docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
        "$config_path" "$host" "$address" <<'PY'
import ipaddress
import os
import pathlib
import re
import subprocess
import sys
import tempfile

path = pathlib.Path(sys.argv[1])
host = sys.argv[2].strip().lower().rstrip(".")
address = sys.argv[3]
if not re.fullmatch(r"[a-z0-9]([-a-z0-9.]*[a-z0-9])?", host) or ".." in host:
    raise SystemExit(f"invalid DNS record hostname: {host!r}")
if str(ipaddress.IPv4Address(address)) != address:
    raise SystemExit(f"invalid DNS record address: {address}")
try:
    content = path.read_text(encoding="ascii")
except FileNotFoundError:
    raise SystemExit(f"CaaS tenant resolver configuration {path} is missing")
line = f"host-record={host},{address}"
if line in content.splitlines():
    print("unchanged")
    raise SystemExit(0)
if content and not content.endswith("\n"):
    content += "\n"
content += line + "\n"
descriptor, temporary = tempfile.mkstemp(prefix=f".{path.name}.record.", dir=path.parent)
try:
    os.fchmod(descriptor, 0o600)
    with os.fdopen(descriptor, "w", encoding="ascii") as stream:
        stream.write(content)
        stream.flush()
        os.fsync(stream.fileno())
    subprocess.run(
        ["dnsmasq", "--test", f"--conf-file={temporary}"],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    os.replace(temporary, path)
except Exception:
    try:
        os.unlink(temporary)
    except FileNotFoundError:
        pass
    raise
print("changed")
PY
)" || return 1
    if [[ "$changed" == unchanged ]]; then
        return 0
    fi
    [[ "$changed" == changed ]] || return 1
    caas_preflight_stop_tenant_dns "$pid_file" || return 1
    docker exec -d "$CONTAINERLAB_NET_NODE" dnsmasq --keep-in-foreground \
        --conf-file="$config_path" >/dev/null 2>&1 || return 1
    for ((attempt = 1; attempt <= 30; attempt++)); do
        if docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
            "$pid_file" "$FABRIC_DNS_SERVER" "$CAAS_TENANT_DNS_PORT" <<'PY' >/dev/null 2>&1
import os
import pathlib
import socket
import sys

pid_file, host, port = sys.argv[1:]
pid = int(pathlib.Path(pid_file).read_text().strip())
os.kill(pid, 0)
connection = socket.create_connection((host, int(port)), timeout=1)
connection.close()
PY
        then
            return 0
        fi
        sleep 0.2
    done
    return 1
}

caas_preflight_ensure_tenant_api_bridge() {
    local subnet_id="$1" api_ip="$2" api_host="$3" api_int_host="$4"
    local api_endpoint="$5" api_port="${6:-6443}"
    [[ -n "$subnet_id" && -n "$api_ip" && -n "$api_host" && -n "$api_int_host" ]] \
        || return 1
    [[ -n "$api_endpoint" ]] || return 1
    caas_preflight_ensure_tenant_api_proxy "$api_endpoint" "$api_port" || return 1
    caas_preflight_ensure_tenant_api_dnat "$subnet_id" "$api_ip" "$api_port" || return 1
    caas_preflight_ensure_tenant_dns_record "$api_host" "$api_ip" || return 1
    caas_preflight_ensure_tenant_dns_record "$api_int_host" "$api_ip" || return 1
}

caas_preflight_cleanup_tenant_api_bridge() {
    local subnet_id="${1:-}"
    local identity vn_uid namespace pid attempt
    if [[ -n "$subnet_id" ]]; then
        identity="$(caas_preflight_tenant_dhcp_identity "$subnet_id" 2>/dev/null || true)"
        if [[ -n "$identity" ]]; then
            vn_uid="$(sed -n '1p' <<<"$identity")"
            namespace="$(caas_preflight_tenant_namespace "$vn_uid" 2>/dev/null || true)"
            if [[ -n "$namespace" ]]; then
                docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
                    "$namespace" <<'PY' >/dev/null 2>&1 || true
import shlex
import subprocess
import sys

namespace = sys.argv[1]
marker = "osac-caas-tenant-api-proxy"
result = subprocess.run(
    ["ip", "netns", "exec", namespace, "iptables", "-t", "nat", "-S", "PREROUTING"],
    check=False,
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
if result.returncode == 0:
    for line in result.stdout.splitlines():
        fields = shlex.split(line)
        if fields[:2] == ["-A", "PREROUTING"] and marker in fields:
            subprocess.run(
                ["ip", "netns", "exec", namespace, "iptables", "-t", "nat", "-D", "PREROUTING", *fields[2:]],
                check=False,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
PY
            fi
        fi
    fi
    pid="$(docker exec "$CONTAINERLAB_NET_NODE" cat "$CAAS_TENANT_API_PROXY_PID_FILE" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
        docker exec "$CONTAINERLAB_NET_NODE" kill -TERM "$pid" >/dev/null 2>&1 || true
        for ((attempt = 1; attempt <= 20; attempt++)); do
            docker exec "$CONTAINERLAB_NET_NODE" kill -0 "$pid" >/dev/null 2>&1 || break
            sleep 0.25
        done
        docker exec "$CONTAINERLAB_NET_NODE" kill -KILL "$pid" >/dev/null 2>&1 || true
    fi
    docker exec "$CONTAINERLAB_NET_NODE" rm -f \
        "$CAAS_TENANT_API_PROXY_CONFIG" "$CAAS_TENANT_API_PROXY_PID_FILE" \
        "$CAAS_TENANT_API_PROXY_SCRIPT" >/dev/null 2>&1 || true
}

caas_preflight_assisted_service_host() {
    local route_json host attempt
    for ((attempt = 1; attempt <= 30; attempt++)); do
        if route_json="$(oc get route assisted-service -n multicluster-engine -o json 2>/dev/null)" \
            && host="$(jq -er '.spec.host | select(type == "string" and length > 0)' \
                <<<"$route_json" 2>/dev/null)" \
            && jq -e --arg host "$host" '
              any(.status.ingress[]?;
                .host == $host
                and any(.conditions[]?; .type == "Admitted" and .status == "True"))' \
                <<<"$route_json" >/dev/null 2>&1; then
            printf '%s\n' "$host"
            return 0
        fi
        sleep 2
    done
    printf 'ERROR: Assisted Service Route is not admitted in multicluster-engine\n' >&2
    return 1
}

caas_preflight_stop_edge_proxy() {
    local script="$1" pid_file="$2" pid attempt alive
    local -a candidates=()
    if [[ -f "$pid_file" ]]; then
        pid="$(cat "$pid_file" 2>/dev/null || true)"
        [[ "$pid" =~ ^[1-9][0-9]*$ ]] && candidates+=("$pid")
    fi
    while IFS= read -r pid; do
        [[ -n "$pid" && "$pid" =~ ^[1-9][0-9]*$ ]] && candidates+=("$pid")
    done < <(pgrep -f -- "python3 ${script}" 2>/dev/null || true)
    for pid in "${candidates[@]}"; do
        [[ "$pid" != "$$" ]] || continue
        [[ -r "/proc/${pid}/cmdline" ]] || continue
        if ! tr '\0' ' ' <"/proc/${pid}/cmdline" | grep -Fq -- "$script"; then
            continue
        fi
        kill -TERM "$pid" 2>/dev/null || true
    done
    for ((attempt = 1; attempt <= 20; attempt++)); do
        alive=false
        for pid in "${candidates[@]}"; do
            [[ "$pid" != "$$" && -r "/proc/${pid}/cmdline" ]] || continue
            if bmaas_process_running "$pid" 2>/dev/null; then
                alive=true
            fi
        done
        [[ "$alive" == true ]] || break
        sleep 0.25
    done
    for pid in "${candidates[@]}"; do
        [[ -r "/proc/${pid}/cmdline" ]] || continue
        if bmaas_process_running "$pid" 2>/dev/null; then
            kill -KILL "$pid" 2>/dev/null || true
        fi
    done
    rm -f "$pid_file"
}

caas_preflight_write_edge_proxy_script() {
    local script="$1" tmp
    tmp="${script}.tmp.$$"
    cat >"$tmp" <<'PROXY_PY'
#!/usr/bin/env python3
"""Minimal TLS passthrough proxy for the lab Assisted Service preflight."""

from __future__ import annotations

import argparse
import datetime
import os
import pathlib
import re
import select
import signal
import socket
import sys
import threading
import time


def log_line(log_file, message: str) -> None:
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    with open(log_file, "a", encoding="utf-8") as stream:
        stream.write(f"{stamp} {message}\n")
        stream.flush()


def recv_exact(connection: socket.socket, count: int) -> bytes:
    chunks = bytearray()
    while len(chunks) < count:
        chunk = connection.recv(count - len(chunks))
        if not chunk:
            raise ValueError("connection closed during TLS hello")
        chunks.extend(chunk)
    return bytes(chunks)


def parse_sni(handshake: bytes) -> str | None:
    if len(handshake) < 4 or handshake[0] != 1:
        raise ValueError("not a TLS ClientHello")
    message_len = int.from_bytes(handshake[1:4], "big")
    if len(handshake) < 4 + message_len:
        raise ValueError("incomplete TLS ClientHello")
    body = handshake[4:4 + message_len]
    offset = 0

    def take(count: int) -> bytes:
        nonlocal offset
        if offset + count > len(body):
            raise ValueError("truncated TLS ClientHello")
        value = body[offset:offset + count]
        offset += count
        return value

    take(2 + 32)
    take(take(1)[0])
    take(int.from_bytes(take(2), "big"))
    take(take(1)[0])
    if offset >= len(body):
        return None
    extensions_len = int.from_bytes(take(2), "big")
    extensions_end = offset + extensions_len
    if extensions_end > len(body):
        raise ValueError("invalid TLS extensions length")
    while offset + 4 <= extensions_end:
        extension_type = int.from_bytes(take(2), "big")
        extension_len = int.from_bytes(take(2), "big")
        if offset + extension_len > extensions_end:
            raise ValueError("truncated TLS extension")
        payload = take(extension_len)
        if extension_type != 0:
            continue
        if len(payload) < 2:
            raise ValueError("truncated TLS server name extension")
        names_len = int.from_bytes(payload[:2], "big")
        if 2 + names_len > len(payload):
            raise ValueError("invalid TLS server name extension")
        position = 2
        while position + 3 <= 2 + names_len:
            name_type = payload[position]
            name_len = int.from_bytes(payload[position + 1:position + 3], "big")
            position += 3
            if position + name_len > len(payload):
                raise ValueError("truncated TLS server name")
            name = payload[position:position + name_len]
            position += name_len
            if name_type == 0:
                return name.decode("ascii").rstrip(".").lower()
        return None
    return None


def read_client_hello(connection: socket.socket) -> tuple[bytes, str | None]:
    raw = bytearray()
    handshake = bytearray()
    for _ in range(8):
        header = recv_exact(connection, 5)
        if header[0] != 0x16:
            raise ValueError("not a TLS handshake record")
        length = int.from_bytes(header[3:5], "big")
        if length <= 0 or length > 18432:
            raise ValueError("invalid TLS record length")
        payload = recv_exact(connection, length)
        raw.extend(header)
        raw.extend(payload)
        handshake.extend(payload)
        if len(handshake) >= 4:
            message_len = int.from_bytes(handshake[1:4], "big")
            if len(handshake) >= 4 + message_len:
                if handshake[0] != 1:
                    raise ValueError("not a TLS ClientHello")
                return bytes(raw), parse_sni(bytes(handshake[:4 + message_len]))
        if len(handshake) > 32768:
            break
    raise ValueError("incomplete TLS ClientHello")


def relay(left: socket.socket, right: socket.socket) -> None:
    sockets = [left, right]
    try:
        while True:
            readable, _, _ = select.select(sockets, [], [])
            if not readable:
                return
            for source in readable:
                destination = right if source is left else left
                data = source.recv(65536)
                if not data:
                    return
                destination.sendall(data)
    finally:
        for endpoint in (left, right):
            try:
                endpoint.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def handle_connection(connection: socket.socket, address: tuple[str, int], config, log_file) -> None:
    source = f"{address[0]}:{address[1]}"
    try:
        connection.settimeout(10)
        if address[0] != config.allow_source:
            log_line(log_file, f"src={source} action=reject reason=source")
            return
        try:
            initial, sni = read_client_hello(connection)
        except (OSError, ValueError) as error:
            log_line(log_file, f"src={source} action=reject reason=tls detail={str(error)[:80]}")
            return
        safe_sni = re.sub(r"[^A-Za-z0-9._-]", "_", sni or "-")
        if sni not in config.allow_sni:
            log_line(log_file, f"src={source} sni={safe_sni} action=reject reason=hostname")
            return
        try:
            upstream = socket.create_connection(
                (config.target_host, config.target_port), timeout=10
            )
        except OSError as error:
            log_line(log_file, f"src={source} sni={safe_sni} action=reject reason=backend detail={str(error)[:80]}")
            return
        log_line(
            log_file,
            f"src={source} sni={safe_sni} action=allow target={config.target_host}:{config.target_port}",
        )
        upstream.sendall(initial)
        connection.settimeout(None)
        upstream.settimeout(None)
        relay(connection, upstream)
    except OSError:
        pass
    finally:
        try:
            connection.close()
        except OSError:
            pass


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--listen-host", required=True)
    parser.add_argument("--listen-port", type=int, required=True)
    parser.add_argument("--allow-source", required=True)
    parser.add_argument("--allow-sni", action="append", required=True)
    parser.add_argument("--target-host", required=True)
    parser.add_argument("--target-port", type=int, required=True)
    parser.add_argument("--log", required=True)
    parser.add_argument("--pidfile", required=True)
    config = parser.parse_args()
    config.allow_sni = sorted({
        value.rstrip(".").lower() for value in config.allow_sni if value.strip()
    })
    if not config.allow_sni:
        print("at least one --allow-sni value is required", file=sys.stderr)
        return 1
    pathlib.Path(config.log).parent.mkdir(parents=True, exist_ok=True)
    os.chmod(config.log, 0o600) if os.path.exists(config.log) else None
    pathlib.Path(config.log).touch(mode=0o600, exist_ok=True)

    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        listener.bind((config.listen_host, config.listen_port))
        listener.listen(128)
    except OSError as error:
        log_line(config.log, f"action=startup-error detail={str(error)[:120]}")
        return 1
    pid_file = pathlib.Path(config.pidfile)
    pid_tmp = pid_file.with_name(pid_file.name + ".tmp")
    pid_tmp.write_text(f"{os.getpid()}\n")
    pid_tmp.chmod(0o600)
    os.replace(pid_tmp, pid_file)

    stopping = threading.Event()
    def stop_handler(_signum, _frame):
        stopping.set()
    signal.signal(signal.SIGTERM, stop_handler)
    signal.signal(signal.SIGINT, stop_handler)
    log_line(
        config.log,
        f"action=listening listen={config.listen_host}:{config.listen_port} "
        f"allow_source={config.allow_source} allow_sni={','.join(config.allow_sni)} "
        f"target={config.target_host}:{config.target_port}",
    )
    try:
        while not stopping.is_set():
            readable, _, _ = select.select([listener], [], [], 0.5)
            if not readable:
                continue
            connection, address = listener.accept()
            threading.Thread(
                target=handle_connection,
                args=(connection, address, config, config.log),
                daemon=True,
            ).start()
    finally:
        listener.close()
        try:
            if pid_file.read_text().strip() == str(os.getpid()):
                pid_file.unlink()
        except OSError:
            pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PROXY_PY
    chmod 0700 "$tmp" || { rm -f "$tmp"; return 1; }
    mv "$tmp" "$script"
}

caas_preflight_edge_proxy_running() {
    local script="$1" pid_file="$2" pid
    [[ -f "$pid_file" ]] || return 1
    pid="$(cat "$pid_file" 2>/dev/null || true)"
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    bmaas_process_running "$pid" || return 1
    [[ -r "/proc/${pid}/cmdline" ]] || return 1
    tr '\0' ' ' <"/proc/${pid}/cmdline" | grep -Fq -- "$script"
}

caas_preflight_ensure_edge_proxy() {
    local listen_host="$1" allow_source="$2" allow_sni="$3"
    local target_host="$4" target_port="$5"
    shift 5
    local state_dir="$CAAS_ASSISTED_EDGE_STATE_DIR"
    local script="${state_dir}/caas-assisted-edge-proxy.py"
    local pid_file="${state_dir}/caas-assisted-edge.pid"
    local log_file="${state_dir}/caas-assisted-edge.log"
    local config_file="${state_dir}/caas-assisted-edge.config.json"
    local desired_config router_pid python_bin setsid_bin attempt allowed_snis sni
    local -a sni_args=()
    mkdir -p "$state_dir" || return 1
    chmod 0700 "$state_dir" || return 1
    allowed_snis="$(printf '%s\n' "$allow_sni" "$@" \
        | jq -R 'gsub("^\\s+|\\s+$"; "") | ascii_downcase | sub("\\.+$"; "") | select(length > 0)' \
        | jq -s 'unique')" || return 1
    (( $(jq 'length' <<<"$allowed_snis") >= 1 )) \
        || { printf 'ERROR: the CaaS edge proxy requires at least one exact SNI hostname\n' >&2; return 1; }
    while IFS= read -r sni; do
        [[ -n "$sni" ]] && sni_args+=(--allow-sni "$sni")
    done < <(jq -r '.[]' <<<"$allowed_snis")
    caas_preflight_write_edge_proxy_script "$script" || return 1
    local script_sha
    script_sha="$(sha256sum "$script" | awk '{print $1}')" || return 1
    desired_config="$(jq -cn --arg listen_host "$listen_host" \
        --arg listen_port "$CAAS_ASSISTED_EDGE_PORT" \
        --arg allow_source "$allow_source" --argjson allow_sni "$allowed_snis" \
        --arg target_host "$target_host" --arg target_port "$target_port" \
        --arg script_sha "$script_sha" '
        {listen_host:$listen_host, listen_port:($listen_port|tonumber),
         allow_source:$allow_source, allow_sni:$allow_sni,
         target_host:$target_host, target_port:($target_port|tonumber),
         script_sha:$script_sha}')" \
        || return 1
    if caas_preflight_edge_proxy_running "$script" "$pid_file" \
        && [[ -f "$config_file" && "$(cat "$config_file" 2>/dev/null || true)" == "$desired_config" ]]; then
        info "Reusing CaaS Assisted Service edge proxy on ${listen_host}:${CAAS_ASSISTED_EDGE_PORT}."
        return 0
    fi
    caas_preflight_stop_edge_proxy "$script" "$pid_file" || return 1
    printf '%s\n' "$desired_config" >"$config_file" || return 1
    chmod 0600 "$config_file" || return 1
    router_pid="$(docker inspect -f '{{.State.Pid}}' "$CONTAINERLAB_UPSTREAM_ROUTER")" \
        || return 1
    [[ "$router_pid" =~ ^[1-9][0-9]*$ ]] || return 1
    python_bin="$(command -v python3)" || return 1
    setsid_bin="$(command -v setsid)" || return 1
    sudo nsenter -t "$router_pid" -n -- "$setsid_bin" --fork "$python_bin" "$script" \
        --listen-host "$listen_host" --listen-port "$CAAS_ASSISTED_EDGE_PORT" \
        --allow-source "$allow_source" "${sni_args[@]}" \
        --target-host "$target_host" --target-port "$target_port" \
        --log "$log_file" --pidfile "$pid_file" </dev/null >>"$log_file" 2>&1 \
        || return 1
    for ((attempt = 1; attempt <= 50; attempt++)); do
        if caas_preflight_edge_proxy_running "$script" "$pid_file" \
            && grep -Fq "action=listening listen=${listen_host}:${CAAS_ASSISTED_EDGE_PORT}" "$log_file" 2>/dev/null; then
            info "Started CaaS Assisted Service edge proxy on ${listen_host}:${CAAS_ASSISTED_EDGE_PORT}."
            return 0
        fi
        sleep 0.2
    done
    [[ -f "$log_file" ]] && tail -n 20 "$log_file" >&2 || true
    printf 'ERROR: CaaS Assisted Service edge proxy did not start on %s:%s\n' \
        "$listen_host" "$CAAS_ASSISTED_EDGE_PORT" >&2
    return 1
}

caas_preflight_stop_tenant_dns() {
    local pid_file="$1" pid attempt alive
    pid="$(docker exec "$CONTAINERLAB_NET_NODE" cat "$pid_file" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[1-9][0-9]*$ ]] \
        && docker exec "$CONTAINERLAB_NET_NODE" sh -c \
            'cmdline="$(tr "\0" " " <"/proc/$1/cmdline" 2>/dev/null || true)"; printf "%s" "$cmdline" | grep -Fq -- "caas-tenant-dnsmasq.conf"' sh "$pid" 2>/dev/null; then
        docker exec "$CONTAINERLAB_NET_NODE" kill -TERM "$pid" 2>/dev/null || true
        for ((attempt = 1; attempt <= 20; attempt++)); do
            if ! docker exec "$CONTAINERLAB_NET_NODE" kill -0 "$pid" 2>/dev/null; then
                break
            fi
            sleep 0.25
        done
        docker exec "$CONTAINERLAB_NET_NODE" kill -KILL "$pid" 2>/dev/null || true
    fi
    docker exec "$CONTAINERLAB_NET_NODE" rm -f "$pid_file" || return 1
}

caas_preflight_ensure_tenant_dns() {
    local assisted_host="$1" edge_address="$2" host_interface="$3"
    shift 3
    local conf_content conf_path pid_file log_file existing desired hosts_json host_records
    conf_path="/etc/agentless-net/caas-tenant-dnsmasq.conf"
    pid_file="/run/osac-caas-tenant-dnsmasq.pid"
    log_file="/run/osac-caas-tenant-dnsmasq.log"
    hosts_json="$(printf '%s\n' "$assisted_host" "$@" \
        | jq -R 'gsub("^\\s+|\\s+$"; "") | ascii_downcase | sub("\\.+$"; "") | select(length > 0)' \
        | jq -s 'unique')" || return 1
    host_records="$(jq -r --arg edge "$edge_address" '.[] | "host-record=\(.),\($edge)"' \
        <<<"$hosts_json")" || return 1
    desired="$(cat <<EOF
# OSAC CaaS tenant resolver for hub management endpoints
port=${CAAS_TENANT_DNS_PORT}
listen-address=${FABRIC_DNS_SERVER}
bind-interfaces
no-hosts
no-resolv
server=${FABRIC_DNS_SERVER}#53
${host_records}
pid-file=${pid_file}
log-facility=${log_file}
cache-size=0
EOF
)"
    existing="$(docker exec "$CONTAINERLAB_NET_NODE" cat "$conf_path" 2>/dev/null || true)"
    if [[ "$existing" != "$desired" ]] \
        || ! docker exec "$CONTAINERLAB_NET_NODE" sh -c \
            'pid="$(cat "$1" 2>/dev/null || true)"; [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null' \
            sh "$pid_file" >/dev/null 2>&1; then
        caas_preflight_stop_tenant_dns "$pid_file" || return 1
        printf '%s\n' "$desired" | docker exec -i "$CONTAINERLAB_NET_NODE" sh -c '
          set -eu
          conf="$1"
          candidate="${conf}.candidate"
          umask 077
          cat >"$candidate"
          dnsmasq --test --conf-file="$candidate" >/dev/null
          mv "$candidate" "$conf"
          chmod 0600 "$conf"
        ' sh "$conf_path" || return 1
        docker exec -d "$CONTAINERLAB_NET_NODE" dnsmasq --keep-in-foreground \
            --conf-file="$conf_path" >/dev/null 2>&1 || return 1
        local attempt
        for ((attempt = 1; attempt <= 30; attempt++)); do
            if docker exec "$CONTAINERLAB_NET_NODE" sh -c \
                'pid="$(cat "$1" 2>/dev/null || true)"; [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null' \
                sh "$pid_file" >/dev/null 2>&1 \
                && docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
                    "$FABRIC_DNS_SERVER" "$CAAS_TENANT_DNS_PORT" <<'PY' >/dev/null 2>&1
import socket
import sys
server, port = sys.argv[1], int(sys.argv[2])
sock = socket.create_connection((server, port), timeout=2)
sock.close()
PY
            then
                break
            fi
            sleep 0.2
        done
        if ! docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
            "$FABRIC_DNS_SERVER" "$CAAS_TENANT_DNS_PORT" <<'PY' >/dev/null 2>&1
import socket
import sys
server, port = sys.argv[1], int(sys.argv[2])
sock = socket.create_connection((server, port), timeout=2)
sock.close()
PY
        then
            printf 'ERROR: CaaS tenant resolver did not start on %s:%s\n' \
                "$FABRIC_DNS_SERVER" "$CAAS_TENANT_DNS_PORT" >&2
            return 1
        fi
        info "Started CaaS tenant resolver on ${FABRIC_DNS_SERVER}:${CAAS_TENANT_DNS_PORT}."
    else
        info "Reusing CaaS tenant resolver on ${FABRIC_DNS_SERVER}:${CAAS_TENANT_DNS_PORT}."
    fi

    docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
        "$host_interface" "$FABRIC_DNS_SERVER" "$CAAS_TENANT_DNS_PORT" <<'PY' || return 1
import shlex
import subprocess
import sys

interface, server, port = sys.argv[1:]
output = subprocess.check_output(
    ["iptables", "-t", "nat", "-S", "PREROUTING"], text=True
)
for line in output.splitlines():
    if "osac-caas-tenant-dns" not in line:
        continue
    fields = shlex.split(line)
    if fields[:2] != ["-A", "PREROUTING"]:
        continue
    subprocess.run(["iptables", "-t", "nat", "-D", "PREROUTING", *fields[2:]], check=True)
for protocol in ("udp", "tcp"):
    subprocess.run([
        "iptables", "-t", "nat", "-I", "PREROUTING", "1",
        "-i", interface, "-p", protocol, "--dport", "53",
        "-m", "comment", "--comment", "osac-caas-tenant-dns",
        "-j", "DNAT", "--to-destination", f"{server}:{port}",
    ], check=True)
PY
    docker exec "$CONTAINERLAB_NET_NODE" sh -c \
        'nslookup -type=A "$1" "$2" 2>/dev/null | grep -Fqw "$3"' \
        sh "$assisted_host" "$FABRIC_DNS_SERVER" "$FABRIC_HUB_ADDRESS" \
        || { printf 'ERROR: The provisioning resolver no longer resolves Assisted Service to %s\n' \
            "$FABRIC_HUB_ADDRESS" >&2; return 1; }
}

caas_preflight_write_edge_state() {
    local listen_host="$1" external_ip="$2" assisted_host="$3" host_interface="$4"
    local target_host="$5" target_port="$6" extra_json="${7:-[]}" state_file tmp
    state_file="${CAAS_ASSISTED_EDGE_STATE_DIR}/caas-assisted-edge.state.json"
    tmp="${state_file}.tmp.$$"
    mkdir -p "$CAAS_ASSISTED_EDGE_STATE_DIR" || return 1
    chmod 0700 "$CAAS_ASSISTED_EDGE_STATE_DIR" || return 1
    jq -n --arg listen_host "$listen_host" --arg external_ip "$external_ip" \
        --arg assisted_host "$assisted_host" --arg host_interface "$host_interface" \
        --arg target_host "$target_host" --arg target_port "$target_port" \
        --argjson extra_hosts "$extra_json" '
      {listen_host:$listen_host, external_ip:$external_ip,
       assisted_host:$assisted_host, host_interface:$host_interface,
       target_host:$target_host, target_port:($target_port|tonumber),
       extra_hosts:$extra_hosts}' >"$tmp" || return 1
    chmod 0600 "$tmp" || { rm -f "$tmp"; return 1; }
    mv "$tmp" "$state_file"
}

caas_assisted_service_publish_hub_host() {
    local host="${1:-}"
    local state_file="${CAAS_ASSISTED_EDGE_STATE_DIR}/caas-assisted-edge.state.json"
    [[ -f "$state_file" ]] || return 0
    [[ -n "$host" ]] || return 1
    local listen_host external_ip assisted_host host_interface target_host target_port
    local extra_json previous_extra_json item
    local -a extra_hosts=()
    listen_host="$(jq -er '.listen_host' "$state_file")" || return 1
    external_ip="$(jq -er '.external_ip' "$state_file")" || return 1
    assisted_host="$(jq -er '.assisted_host' "$state_file")" || return 1
    host_interface="$(jq -er '.host_interface' "$state_file")" || return 1
    target_host="$(jq -er '.target_host' "$state_file")" || return 1
    target_port="$(jq -er '.target_port' "$state_file")" || return 1
    previous_extra_json="$(jq -ce '.extra_hosts // []' "$state_file")" || return 1
    extra_json="$(jq -ce --arg host "$host" '
      ($host | gsub("^\\s+|\\s+$"; "") | ascii_downcase | sub("\\.+$"; "")) as $hostname
      | if ($hostname | length) == 0 then error("empty hub management hostname")
        elif ($hostname | test("[\\s/]")) then error("invalid hub management hostname")
        else ((.extra_hosts // []) + [$hostname]) | unique end' \
        "$state_file")" || return 1
    [[ "$extra_json" != "$previous_extra_json" ]] || return 0
    while IFS= read -r item; do
        [[ -n "$item" ]] && extra_hosts+=("$item")
    done < <(jq -r '.[]' <<<"$extra_json")
    caas_preflight_ensure_edge_proxy "$listen_host" "$external_ip" "$assisted_host" \
        "$target_host" "$target_port" "${extra_hosts[@]}" || return 1
    caas_preflight_ensure_tenant_dns "$assisted_host" "$listen_host" "$host_interface" \
        "${extra_hosts[@]}" || return 1
    caas_preflight_write_edge_state "$listen_host" "$external_ip" "$assisted_host" \
        "$host_interface" "$target_host" "$target_port" "$extra_json" || return 1
    info "Published hub management host ${host} through the CaaS edge proxy."
}

caas_preflight_assert_backend() {
    local assisted_host="$1" ca_file="$2" body_file="$3"
    local router_pid attempt result
    router_pid="$(docker inspect -f '{{.State.Pid}}' "$CONTAINERLAB_UPSTREAM_ROUTER")" \
        || return 1
    [[ "$router_pid" =~ ^[1-9][0-9]*$ ]] || return 1
    for ((attempt = 1; attempt <= 30; attempt++)); do
        rm -f "$body_file"
        if result="$(sudo nsenter -t "$router_pid" -n -- curl --noproxy '*' \
            -sS --connect-timeout 3 --max-time 10 --cacert "$ca_file" \
            --resolve "${assisted_host}:443:${FABRIC_HUB_ADDRESS}" \
            "https://${assisted_host}/health" -o "$body_file" \
            -w '%{http_code} %{remote_ip}' 2>/dev/null)" \
            && [[ "$result" == "200 ${FABRIC_HUB_ADDRESS}" && ! -s "$body_file" ]]; then
            return 0
        fi
        sleep 2
    done
    printf 'ERROR: hub Assisted Service backend is not healthy at %s:443 for %s\n' \
        "$FABRIC_HUB_ADDRESS" "$assisted_host" >&2
    return 1
}

caas_preflight_write_attachment_vars() {
    local subnet_id="$1" api_id="$2" attachment_uid="$3" mac="$4"
    local task="$5" output_file="$6" subnet_cr manager_name manager_role
    subnet_cr="$(subnet_cr_json "$subnet_id" "")" || return 1
    manager_name="$(jq -er '.status.networkManagers.fabric.name
        | select(type == "string" and length > 0)' <<<"$subnet_cr")" || return 1
    manager_role="$(jq -er '.status.networkManagers.fabric.ansibleRole
        | select(type == "string" and length > 0)' <<<"$subnet_cr")" || return 1
    jq -n --arg namespace "$OSAC_NAMESPACE" --arg api_id "$api_id" \
        --arg attachment_uid "$attachment_uid" --arg subnet_id "$subnet_id" \
        --arg mac "${mac,,}" --arg host_name "osac-e2e-a1" --arg task "$task" \
        --arg manager_name "$manager_name" --arg manager_role "$manager_role" \
        --argjson subnet_input "$(jq -ce '.status.taskInput' <<<"$subnet_cr")" '
      {
        osac_job_vars: {
          task: $task,
          manager: {name: $manager_name, type: "fabric", ansible_role: $manager_role},
          resource: {
            apiVersion: "osac.openshift.io/v1alpha1",
            kind: "NetworkAttachment",
            id: $api_id,
            metadata: {
              name: ("baremetalinstance-" + $api_id),
              namespace: $namespace,
              uid: $attachment_uid,
              generation: 1
            },
            spec: {
              target: {kind: "BareMetalInstance", id: $api_id},
              subnet: $subnet_id
            }
          },
          tenant: $subnet_input.tenant,
          target: {kind: "BareMetalInstance", id: $api_id, host_name: $host_name},
          network_attachment: {
            subnet: $subnet_id,
            interface: {type: "physical", name: "eth0", mac_address: $mac},
            security_group_ids: []
          },
          virtual_network: $subnet_input.virtual_network,
          subnet: $subnet_input.resource,
          ipam: $subnet_input.ipam
        }
      }' >"$output_file" || return 1
    chmod 0600 "$output_file"
}

caas_preflight_create_probe_client() {
    local container="$1" link="$2" hook_file="$3"
    local parent="leaf1-swp2" pid mac
    ip link show dev "$parent" >/dev/null 2>&1 \
        || { printf 'ERROR: Containerlab host port %s is missing\n' "$parent" >&2; return 1; }
    docker image inspect "$CLIENT_IMAGE" >/dev/null 2>&1 || docker pull "$CLIENT_IMAGE" >/dev/null 2>&1 \
        || { printf 'ERROR: could not obtain DHCP client image %s\n' "$CLIENT_IMAGE" >&2; return 1; }
    docker run -d --name "$container" \
        --label io.osac.e2e.runner=vlan-e2e \
        --label io.osac.e2e.caas-preflight=assisted-service \
        --label "io.osac.e2e.run-dir=${TEMP_DIR}" \
        --network none --cap-add NET_ADMIN --cap-add NET_RAW "$CLIENT_IMAGE" \
        sh -c 'while true; do sleep 3600; done' >/dev/null \
        || { printf 'ERROR: could not create CaaS preflight DHCP client container\n' >&2; return 1; }
    sudo ip link add link "$parent" name "$link" type macvlan mode bridge \
        || { printf 'ERROR: could not create CaaS preflight client link %s on %s\n' "$link" "$parent" >&2; return 1; }
    pid="$(docker inspect -f '{{.State.Pid}}' "$container")" || return 1
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    sudo ip link set dev "$link" netns "$pid" \
        || { printf 'ERROR: could not attach CaaS preflight client link to container\n' >&2; return 1; }
    docker exec "$container" ip link set dev "$link" name eth0 || return 1
    docker exec "$container" ip link set dev lo up || return 1
    # The Containerlab veth parent uses a large lab MTU, while the tenant
    # Subnet path and worker NIC use 1500-byte Ethernet frames. Keep the
    # synthetic client at the tenant path MTU so TLS ClientHellos are not
    # dropped as oversized frames after the switch handoff.
    docker exec "$container" ip link set dev eth0 mtu "$CAAS_PREFLIGHT_CLIENT_MTU" || return 1
    docker exec "$container" ip link set dev eth0 up || return 1
    docker exec "$container" mkdir -p /usr/local/sbin || return 1
    docker cp "$hook_file" "$container:/usr/local/sbin/osac-udhcpc-hook.sh" >/dev/null || return 1
    docker exec "$container" chmod 0700 /usr/local/sbin/osac-udhcpc-hook.sh || return 1
    mac="$(docker exec "$container" cat /sys/class/net/eth0/address)" || return 1
    mac="${mac,,}"
    [[ "$mac" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] \
        || { printf 'ERROR: could not read CaaS preflight client MAC\n' >&2; return 1; }
    printf '%s\n' "$mac"
}

caas_preflight_start_probe_lease() {
    local container="$1" lease_file="$2" attempt
    docker exec "$container" rm -f /run/osac-dhcp/lease.json || return 1
    docker exec -d "$container" udhcpc -f -n -i eth0 \
        -s /usr/local/sbin/osac-udhcpc-hook.sh -t 60 -T 2 || return 1
    for ((attempt = 1; attempt <= 45; attempt++)); do
        if docker exec "$container" test -s /run/osac-dhcp/lease.json; then
            docker exec "$container" cat /run/osac-dhcp/lease.json >"$lease_file" || return 1
            if jq -e '.address and .netmask and .router and .mac' "$lease_file" >/dev/null 2>&1; then
                return 0
            fi
        fi
        sleep 2
    done
    printf 'ERROR: CaaS preflight DHCP client did not receive a lease\n' >&2
    return 1
}

caas_preflight_validate_lease() {
    local lease_file="$1" subnet_input_file="$2" mac="$3"
    local expected_dns="${4:-}"
    python3 - "$lease_file" "$subnet_input_file" "$mac" "$expected_dns" <<'PY'
import ipaddress
import json
import pathlib
import sys

lease = json.loads(pathlib.Path(sys.argv[1]).read_text())
subnet_input = json.loads(pathlib.Path(sys.argv[2]).read_text())
expected_mac = sys.argv[3].lower()
expected_dns = sys.argv[4]
ipam = subnet_input["ipam"]
network = ipaddress.ip_network(subnet_input["resource"]["spec"]["ipv4Cidr"], strict=True)
address = ipaddress.IPv4Address(lease["address"])
gateway = ipaddress.IPv4Address(ipam["gateway_ipv4"])
physical = [ipaddress.ip_network(value, strict=True) for value in ipam.get("physical_ipv4_cidrs", [])]
vip = [ipaddress.ip_network(value, strict=True) for value in ipam.get("lb_vip_ipv4_cidrs", [])]
if address not in network or not any(address in item for item in physical):
    raise SystemExit(f"preflight lease {address} is outside the Subnet physical ranges")
if address in [network.network_address, network.broadcast_address, gateway]:
    raise SystemExit(f"preflight lease {address} conflicts with Subnet reservations")
if any(address in item for item in vip):
    raise SystemExit(f"preflight lease {address} overlaps the LB VIP range")
if lease.get("router") != str(gateway):
    raise SystemExit(f"preflight lease gateway {lease.get('router')} does not match {gateway}")
if lease.get("netmask") != str(network.netmask):
    raise SystemExit(f"preflight lease netmask {lease.get('netmask')} does not match {network.netmask}")
if str(lease.get("mac", "")).lower() != expected_mac:
    raise SystemExit("preflight lease MAC does not match the client interface")
if expected_dns:
    dns_servers = [item for item in str(lease.get("dns", "")).split() if item]
    if dns_servers != [expected_dns]:
        raise SystemExit(
            f"preflight lease DNS servers {dns_servers} do not match {expected_dns}"
        )
PY
}

caas_preflight_query_provider_lease() {
    local subnet_id="$1" api_id="$2" attachment_uid="$3" mac="$4"
    local lease_file="$5" attempt vars_file result_file lease_ip
    lease_ip="$(jq -er '.address' "$lease_file")" || return 1
    for ((attempt = 1; attempt <= 10; attempt++)); do
        vars_file="${TEMP_DIR}/caas-preflight-query-dhcp-${attempt}.json"
        result_file="${TEMP_DIR}/caas-preflight-query-dhcp-result-${attempt}.json"
        caas_preflight_write_attachment_vars "$subnet_id" "$api_id" \
            "$attachment_uid" "$mac" query_dhcp_lease "$vars_file" || return 1
        if caas_preflight_run_aap_job query_dhcp_lease "$vars_file" "$result_file" \
            && jq -e --arg ip "$lease_ip" --arg mac "${mac,,}" '
              .artifacts.osac_result.dhcp_lease.ip_address == $ip
              and ((.artifacts.osac_result.dhcp_lease.mac_address | ascii_downcase) == $mac)' \
                "$result_file" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    printf 'ERROR: AAP did not confirm the CaaS preflight DHCP lease for %s\n' "$mac" >&2
    return 1
}

caas_preflight_assert_attachment_state() {
    local api_id="$1" subnet_id="$2" mac="$3" lease_file="$4"
    local address expected_switch="${CONTAINERLAB_PREFIX}-leaf-1"
    address="$(jq -er '.address' "$lease_file")" || return 1
    docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
        "$AGENTLESS_NET_STATE_FILE" "$api_id" "$subnet_id" "$mac" "$address" \
        "$OSAC_TENANT" "osac-e2e-a1" "$expected_switch" <<'PY'
import json
import pathlib
import sqlite3
import sys

path, api_id, subnet_id, mac, address, tenant, host_name, expected_switch = sys.argv[1:]
if not pathlib.Path(path).exists():
    raise SystemExit("AgentlessNet state database is missing")
connection = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=30)
try:
    row = connection.execute(
        "SELECT uid, tenant_id, subnet_uid, host_name, interface_name, "
        "mac_address, address, phase, payload FROM network_attachments WHERE uid = ?",
        (api_id,),
    ).fetchall()
    if len(row) != 1:
        raise SystemExit("CaaS preflight NetworkAttachment state entry is missing or duplicated")
    uid, row_tenant, row_subnet, row_host, row_interface, row_mac, row_address, phase, payload = row[0]
    row_mac = (row_mac or "").lower()
    entry = json.loads(payload)
    entry["api_id"] = uid
    if not (
        uid == api_id
        and row_tenant == tenant
        and row_subnet == subnet_id
        and row_host == host_name
        and row_interface == "eth0"
        and row_mac == mac.lower()
        and row_address == address
        and phase == "ready"
        and entry.get("uid") == uid
        and entry.get("api_id") == uid
    ):
        raise SystemExit("CaaS preflight NetworkAttachment state does not match its snapshots")
    ports = entry.get("ports")
    if not isinstance(ports, list) or not ports:
        raise SystemExit("CaaS preflight NetworkAttachment has no saved port claims")
    if len([item for item in ports if isinstance(item, dict) and item.get("selected") is True]) != 1:
        raise SystemExit("CaaS preflight NetworkAttachment must select exactly one port")
    port_rows = connection.execute(
        "SELECT switch_name, port_name FROM network_attachment_ports WHERE attachment_uid = ?",
        (api_id,),
    ).fetchall()
    if port_rows != [(expected_switch, "swp2")]:
        raise SystemExit("CaaS preflight NetworkAttachment did not claim leaf-1 swp2")
finally:
    connection.close()
PY
    [[ $? -eq 0 ]] \
        || { printf 'ERROR: CaaS preflight attachment state verification failed\n' >&2; return 1; }
}

caas_preflight_assert_attachment_absent() {
    local api_id="$1"
    docker exec -i "$CONTAINERLAB_NET_NODE" python3 - \
        "$AGENTLESS_NET_STATE_FILE" "$api_id" "$OSAC_TENANT" <<'PY'
import pathlib
import sqlite3
import sys

path, api_id, tenant = sys.argv[1:]
if not pathlib.Path(path).exists():
    raise SystemExit("AgentlessNet state database is missing")
connection = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=30)
try:
    attach_rows = connection.execute(
        "SELECT count(*) FROM network_attachments WHERE uid = ?", (api_id,)
    ).fetchone()[0]
    port_rows = connection.execute(
        "SELECT count(*) FROM network_attachment_ports WHERE attachment_uid = ?",
        (api_id,),
    ).fetchone()[0]
    tombstone = connection.execute(
        "SELECT count(*) FROM deleted_resources "
        "WHERE kind = 'NetworkAttachment' AND uid = ? AND tenant_id = ?",
        (api_id, tenant),
    ).fetchone()[0]
finally:
    connection.close()
if attach_rows != 0 or port_rows != 0 or tombstone != 1:
    raise SystemExit(
        f"CaaS preflight NetworkAttachment {api_id} remains claimed or has no delete tombstone"
    )
PY
}

caas_preflight_client_exec() {
    local container="$1" resolv_file="$2" pid unshare_bin nsenter_bin
    shift 2
    pid="$(docker inspect -f '{{.State.Pid}}' "$container")" || return 1
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    unshare_bin="$(command -v unshare)" || return 1
    nsenter_bin="$(command -v nsenter)" || return 1
    sudo "$unshare_bin" -m --propagation private /bin/sh -c '
      mount --bind "$1" /etc/resolv.conf || exit 1
      shift
      exec "$@"
    ' sh "$resolv_file" "$nsenter_bin" -t "$pid" -n -- "$@"
}

caas_preflight_run_probe() {
    local state_file="$1" subnet_id="$2" assisted_host="$3" external_ip="$4"
    local host_interface="$5" ca_file="$6" edge_address="$7"
    local probe_token container link api_id attachment_uid hook_file resolv_file
    local mac lease_file subnet_input_file vars_file result_file body_file
    local log_file log_offset output result subnet_input_json other_host dns_server
    probe_token="$(python3 -c 'import secrets; print(secrets.token_hex(4))')"
    container="osac-6752-caas-preflight-${probe_token}"
    link="cp-${probe_token:0:6}"
    api_id="$(python3 -c 'import uuid; print(uuid.uuid4())')"
    attachment_uid="$(python3 -c 'import uuid; print(uuid.uuid4())')"
    hook_file="${TEMP_DIR}/caas-preflight-udhcpc-hook.sh"
    resolv_file="${TEMP_DIR}/caas-preflight-resolv.conf"
    lease_file="${TEMP_DIR}/caas-preflight-lease.json"
    subnet_input_file="${TEMP_DIR}/caas-preflight-subnet-input.json"
    body_file="${TEMP_DIR}/caas-preflight-health.body"
    vars_file="${TEMP_DIR}/caas-preflight-apply-vars.json"
    result_file="${TEMP_DIR}/caas-preflight-apply-result.json"
    caas_preflight_write_probe_state "$state_file" "$container" "$link" \
        "$api_id" "$attachment_uid" "$subnet_id" "" || die "Could not record CaaS preflight client state"
    caas_preflight_write_udhcpc_hook "$hook_file" || die "Could not write CaaS preflight DHCP hook"
    subnet_input_json="$(caas_preflight_subnet_input_json "$subnet_id")" \
        || die "Could not read the default Subnet snapshot for the CaaS preflight"
    printf '%s\n' "$subnet_input_json" >"$subnet_input_file" || die "Could not save Subnet snapshot"
    chmod 0600 "$subnet_input_file"
    mac="$(caas_preflight_create_probe_client "$container" "$link" "$hook_file")" \
        || die "Could not prepare the CaaS preflight DHCP client on leaf-1 swp2"
    caas_preflight_write_probe_state "$state_file" "$container" "$link" \
        "$api_id" "$attachment_uid" "$subnet_id" "$mac" \
        || die "Could not record the CaaS preflight client MAC"
    caas_preflight_write_attachment_vars "$subnet_id" "$api_id" "$attachment_uid" \
        "$mac" apply_network_attachment "$vars_file" \
        || die "Could not build the CaaS preflight NetworkAttachment task input"
    caas_preflight_run_aap_job apply_network_attachment "$vars_file" "$result_file" \
        || die "AAP could not attach the CaaS preflight client to the default Subnet"
    caas_preflight_ensure_tenant_dhcp_dns "$subnet_id" "$FABRIC_DNS_SERVER" \
        || die "Could not advertise the CaaS tenant resolver over DHCP"
    caas_preflight_start_probe_lease "$container" "$lease_file" \
        || die "CaaS preflight DHCP client did not obtain a lease"
    caas_preflight_validate_lease "$lease_file" "$subnet_input_file" "$mac" \
        "$FABRIC_DNS_SERVER" \
        || die "CaaS preflight DHCP lease does not match the default Subnet"
    dns_server="$(jq -er '.dns
        | split(" ")
        | map(select(length > 0))
        | if length == 1 then .[0] else empty end' "$lease_file")" \
        || die "CaaS preflight DHCP lease did not advertise one DNS server"
    caas_preflight_write_resolv_conf "$resolv_file" "$dns_server" \
        || die "Could not write CaaS preflight resolver configuration"
    caas_preflight_query_provider_lease "$subnet_id" "$api_id" "$attachment_uid" \
        "$mac" "$lease_file" \
        || die "AAP could not verify the CaaS preflight DHCP lease"
    caas_preflight_assert_attachment_state "$api_id" "$subnet_id" "$mac" "$lease_file" \
        || die "CaaS preflight NetworkAttachment state verification failed"

    output="$(caas_preflight_client_exec "$container" "$resolv_file" \
        getent ahostsv4 "$assisted_host")" \
        || die "CaaS preflight could not resolve ${assisted_host} from the tenant network"
    awk -v ip="$edge_address" '$1 == ip { found = 1 } END { exit !found }' <<<"$output" \
        || die "CaaS preflight tenant DNS did not resolve ${assisted_host} to ${edge_address}"
    other_host="oauth-openshift.${assisted_host#*.}"
    output="$(caas_preflight_client_exec "$container" "$resolv_file" \
        getent ahostsv4 "$other_host")" \
        || die "CaaS preflight could not resolve the unrelated hub hostname ${other_host}"
    awk -v ip="$FABRIC_HUB_ADDRESS" '$1 == ip { found = 1 } END { exit !found }' <<<"$output" \
        || die "CaaS preflight tenant DNS did not leave ${other_host} on the hub fabric address"
    body_file="${TEMP_DIR}/caas-preflight-health.body"
    log_file="${CAAS_ASSISTED_EDGE_STATE_DIR}/caas-assisted-edge.log"
    log_offset="$(stat -c '%s' "$log_file" 2>/dev/null || printf '0')"
    rm -f "$body_file"
    result="$(caas_preflight_client_exec "$container" "$resolv_file" \
        curl --noproxy '*' -fsS --connect-timeout 5 --max-time 15 \
        --cacert "$ca_file" -o "$body_file" -w '%{http_code} %{remote_ip}' \
        "https://${assisted_host}/health")" \
        || die "CaaS preflight HTTPS request to ${assisted_host} failed from the tenant network"
    [[ "$result" == "200 ${edge_address}" ]] \
        || die "CaaS preflight HTTPS response was not 200 from ${edge_address}: ${result}"
    [[ ! -s "$body_file" ]] \
        || die "CaaS preflight unexpected Assisted Service health response body"
    if ! tail -c +"$((log_offset + 1))" "$log_file" 2>/dev/null \
        | awk -v src="src=${external_ip}:" -v sni="sni=${assisted_host}" '
          index($0, src) && index($0, sni) && index($0, "action=allow") { found = 1 }
          END { exit !found }'; then
        die "CaaS preflight edge proxy did not log source ${external_ip} for ${assisted_host}"
    fi
    if caas_preflight_client_exec "$container" "$resolv_file" \
        timeout 5 openssl s_client -connect "${edge_address}:443" \
        -servername "$other_host" -brief >/dev/null 2>&1; then
        die "CaaS preflight edge proxy accepted an unrelated TLS hostname ${other_host}"
    fi
    if caas_preflight_client_exec "$container" "$resolv_file" \
        curl --noproxy '*' -sS --connect-timeout 2 --max-time 3 -k \
        "https://${FABRIC_HUB_ADDRESS}/health" >/dev/null 2>&1; then
        die "CaaS preflight tenant network can reach the hub fabric address directly"
    fi
    if caas_preflight_client_exec "$container" "$resolv_file" \
        curl --noproxy '*' -sS --connect-timeout 2 --max-time 3 -k \
        "http://${ADMIN_NETNODE_ADDRESS}:${ADMIN_NETNODE_SSH_PORT}/" >/dev/null 2>&1; then
        die "CaaS preflight tenant network can reach the administration network"
    fi
    local client_checks_file="${TEMP_DIR}/caas-preflight-checks.log"
    printf 'proxy_source=%s edge=%s host=%s\n' "$external_ip" "$edge_address" "$assisted_host" \
        >"$client_checks_file" || true
    chmod 0600 "$client_checks_file"
}

caas_preflight_offboard_probe() {
    local state_file="$1" api_id="$2" attachment_uid="$3" subnet_id="$4" mac="$5"
    local vars_file result_file
    vars_file="${TEMP_DIR}/caas-preflight-delete-vars.json"
    result_file="${TEMP_DIR}/caas-preflight-delete-result.json"
    caas_preflight_write_attachment_vars "$subnet_id" "$api_id" \
        "$attachment_uid" "$mac" delete_network_attachment "$vars_file" \
        || return 1
    caas_preflight_run_aap_job delete_network_attachment "$vars_file" "$result_file" \
        || return 1
    caas_preflight_assert_attachment_absent "$api_id" || return 1
}

caas_preflight_assert_switch_port_restored() {
    local switch_json vlan_id
    vlan_id="$(bmaas_provisioning_vlan_id)" || return 1
    switch_json="$(switch_admin_exec "${CONTAINERLAB_PREFIX}-leaf-1" \
        bridge -j vlan show dev swp2)" || return 1
    jq -e --argjson vlan "$vlan_id" '
      length == 1
      and .[0].ifname == "swp2"
      and (.[0].vlans | length == 1)
      and (.[0].vlans[0].vlan | tonumber) == $vlan
      and (.[0].vlans[0].flags | index("PVID") != null)
      and (.[0].vlans[0].flags | index("Egress Untagged") != null)' \
        <<<"$switch_json" >/dev/null \
        || { printf 'ERROR: CaaS preflight port leaf-1/swp2 did not return to provisioning VLAN\n' >&2; return 1; }
}

caas_preflight_cleanup_probe() {
    local state_file="$1" container link api_id attachment_uid subnet_id mac failed=false
    [[ -f "$state_file" ]] || return 0
    container="$(caas_preflight_probe_state_value "$state_file" container 2>/dev/null || true)"
    link="$(caas_preflight_probe_state_value "$state_file" link 2>/dev/null || true)"
    api_id="$(caas_preflight_probe_state_value "$state_file" api_id 2>/dev/null || true)"
    attachment_uid="$(caas_preflight_probe_state_value "$state_file" attachment_uid 2>/dev/null || true)"
    subnet_id="$(caas_preflight_probe_state_value "$state_file" subnet_id 2>/dev/null || true)"
    mac="$(caas_preflight_probe_state_value "$state_file" mac 2>/dev/null || true)"
    if [[ -n "$container" ]] && docker inspect "$container" >/dev/null 2>&1; then
        docker exec "$container" sh -c '
          for proc in /proc/[0-9]*; do
            [ -r "$proc/comm" ] || continue
            if [ "$(cat "$proc/comm" 2>/dev/null || true)" = "udhcpc" ]; then
              kill "${proc#/proc/}" 2>/dev/null || true
            fi
          done
          ip address flush dev eth0 >/dev/null 2>&1 || true
          ip route flush dev eth0 >/dev/null 2>&1 || true
        ' >/dev/null 2>&1 || true
    fi
    if [[ -n "$api_id" && -n "$attachment_uid" && -n "$subnet_id" && -n "$mac" ]]; then
        if ! caas_preflight_offboard_probe "$state_file" "$api_id" \
            "$attachment_uid" "$subnet_id" "$mac"; then
            printf 'ERROR: CaaS preflight NetworkAttachment cleanup failed for %s\n' "$api_id" >&2
            failed=true
        fi
    fi
    if [[ -n "$subnet_id" ]]; then
        if ! caas_preflight_assert_switch_port_restored; then
            failed=true
        fi
    fi
    if [[ -n "$container" ]] && docker inspect "$container" >/dev/null 2>&1; then
        docker rm -f "$container" >/dev/null || failed=true
    fi
    if [[ -n "$link" ]] && sudo ip link show dev "$link" >/dev/null 2>&1; then
        sudo ip link delete dev "$link" >/dev/null || failed=true
    fi
    [[ "$failed" == false ]]
}

caas_assisted_service_access_preflight() {
    local state_file="${TEMP_DIR}/caas-preflight-probe.json"
    local subnet_id vn_id assisted_host external_ip host_interface ca_file
    local edge_address="$CAAS_ASSISTED_EDGE_LISTEN_ADDRESS"
    local probe_rc=0 cleanup_rc=0
    CAAS_PREFLIGHT_PROBE_STATE_FILE="$state_file"
    rm -f "$state_file"
    subnet_id="$(caas_preflight_default_subnet_id)" \
        || { printf 'ERROR: could not resolve the tenant default Subnet for the CaaS preflight\n' >&2; return 1; }
    caas_preflight_cleanup_tenant_api_bridge "$subnet_id" \
        || { printf 'ERROR: could not clean up the previous CaaS teardown API bridge\n' >&2; return 1; }
    vn_id="$(caas_preflight_virtual_network_id "$subnet_id")" \
        || { printf 'ERROR: could not resolve the VirtualNetwork for the CaaS preflight\n' >&2; return 1; }
    assisted_host="$(caas_preflight_assisted_service_host)" \
        || { printf 'ERROR: could not resolve the hub Assisted Service Route\n' >&2; return 1; }
    external_ip="$(caas_preflight_nat_gateway_external_ip "$vn_id")" \
        || { printf 'ERROR: could not resolve the tenant NATGateway ExternalIP for the CaaS preflight\n' >&2; return 1; }
    host_interface="$(caas_preflight_tenant_host_interface "$vn_id")" \
        || { printf 'ERROR: could not resolve the tenant uplink interface for the CaaS preflight\n' >&2; return 1; }
    ca_file="${TEMP_DIR}/caas-preflight-ingress-ca.pem"
    caas_preflight_prepare_ingress_ca "$ca_file" \
        || { printf 'ERROR: could not read the hub default ingress CA for the CaaS preflight\n' >&2; return 1; }
    caas_preflight_assert_backend "$assisted_host" "$ca_file" "${TEMP_DIR}/caas-preflight-backend.body" \
        || return 1
    caas_preflight_ensure_hub_ipv4_forwarding \
        || { printf 'ERROR: could not enable IPv4 forwarding on the hub node for the CaaS worker API path\n' >&2; return 1; }
    caas_preflight_ensure_edge_proxy "$edge_address" "$external_ip" "$assisted_host" \
        "$FABRIC_HUB_ADDRESS" 443 \
        || { printf 'ERROR: could not start the CaaS Assisted Service edge proxy\n' >&2; return 1; }
    caas_preflight_ensure_tenant_dns "$assisted_host" "$edge_address" "$host_interface" \
        || { printf 'ERROR: could not configure the CaaS tenant resolver\n' >&2; return 1; }
    if ! ( set -euo pipefail
        caas_preflight_run_probe "$state_file" "$subnet_id" "$assisted_host" \
            "$external_ip" "$host_interface" "$ca_file" "$edge_address"
    ); then
        probe_rc=1
    fi
    if [[ -f "$state_file" ]]; then
        if ! caas_preflight_cleanup_probe "$state_file"; then
            cleanup_rc=1
        fi
        if [[ "$cleanup_rc" == 0 ]]; then
            rm -f "$state_file"
            CAAS_PREFLIGHT_PROBE_STATE_FILE=""
        fi
    fi
    if [[ "$probe_rc" != 0 || "$cleanup_rc" != 0 ]]; then
        printf 'ERROR: CaaS Assisted Service tenant-path preflight failed before Cluster creation\n' >&2
        return 1
    fi
    caas_preflight_ensure_tenant_dhcp_dns "$subnet_id" "$FABRIC_DNS_SERVER" \
        || { printf 'ERROR: could not advertise the CaaS tenant resolver over DHCP\n' >&2; return 1; }
    caas_preflight_write_edge_state "$edge_address" "$external_ip" "$assisted_host" \
        "$host_interface" "$FABRIC_HUB_ADDRESS" 443 '[]' \
        || { printf 'ERROR: could not record the CaaS edge preflight state\n' >&2; return 1; }
    info "CaaS Assisted Service tenant-path preflight passed: NATGateway ${external_ip} -> edge ${edge_address} -> hub ${FABRIC_HUB_ADDRESS} for ${assisted_host}, DHCP probe detached on swp2."
}

assert_fabric_isolation() {
    local switch_json owner master attached_bridge hub_default hub_default_count
    local hub_admin_ip router_admin_ip host_bridge_addresses
    resolve_fabric_network
    owner="$(cat "/sys/class/net/${FABRIC_BRIDGE}/ifalias" 2>/dev/null || true)"
    [[ "$owner" == "$FABRIC_BRIDGE_OWNER_ALIAS" ]] \
        || die "Host fabric bridge ${FABRIC_BRIDGE} is not owned by the lab"
    host_bridge_addresses="$(ip -o -4 addr show dev "$FABRIC_BRIDGE" 2>/dev/null \
        | awk '{print $4}')"
    [[ "$host_bridge_addresses" == "${HUB_HOST_ADDRESS}/24" ]] \
        || die "Host fabric bridge ${FABRIC_BRIDGE} must carry only the operator address ${HUB_HOST_ADDRESS}/24: ${host_bridge_addresses:-none}"
    master="$(ip -o link show "$FABRIC_HUB_HOST_LINK" | sed -n 's/.* master \([^ ]*\).*/\1/p')"
    [[ "$master" == "$FABRIC_BRIDGE" ]] \
        || die "Host link ${FABRIC_HUB_HOST_LINK} is not attached to ${FABRIC_BRIDGE}"
    attached_bridge="$(virsh domiflist "$MGMT_VM_NAME" \
        | awk -v mac="$FABRIC_HUB_MAC" '$5 == mac && !found { print $3; found = 1 }')"
    [[ "$attached_bridge" == "$FABRIC_BRIDGE" ]] \
        || die "Hub fabric NIC ${FABRIC_HUB_MAC} is not attached to ${FABRIC_BRIDGE}"
    switch_json="$(switch_admin_exec "$FABRIC_HUB_SWITCH" \
        bridge -j vlan show dev "$FABRIC_HUB_SWITCH_PORT")" \
        || die "Could not read VLAN state for ${FABRIC_HUB_SWITCH}/${FABRIC_HUB_SWITCH_PORT}"
    jq -e --arg port "$FABRIC_HUB_SWITCH_PORT" --argjson vlan 1 '
      length == 1
      and .[0].ifname == $port
      and (.[0].vlans | length == 1)
      and (.[0].vlans[0].vlan | tonumber) == $vlan
      and (.[0].vlans[0].flags | index("PVID") != null)
      and (.[0].vlans[0].flags | index("Egress Untagged") != null)
    ' <<<"$switch_json" >/dev/null \
        || die "Fabric port ${FABRIC_HUB_SWITCH}/${FABRIC_HUB_SWITCH_PORT} is not access VLAN 1 only"

    # Net-node has one fabric address and one administration address, and
    # the administration address is not reachable from fabric/tenant paths.
    docker exec "$CONTAINERLAB_NET_NODE" sh -c '
      ip -o -4 addr show dev eth1 | grep -Fqw "$1/24"
      ip -o -4 addr show dev eth0 | grep -Fqw "$2/24"
    ' sh "$FABRIC_NETNODE_ADDRESS" "$ADMIN_NETNODE_ADDRESS" \
        || die "The net-node does not have independent fabric and administration addresses"
    docker exec "$CONTAINERLAB_NET_NODE" sh -c '
      for iface in eth1 eth2 "osacvn+"; do
        iptables -C INPUT -i "$iface" -d "$1" -j DROP >/dev/null 2>&1
        iptables -C INPUT -i "$iface" -d "$2" -j DROP >/dev/null 2>&1
      done
      iptables -C FORWARD -i eth0 ! -o eth0 -j DROP >/dev/null 2>&1
      iptables -C FORWARD ! -i eth0 -o eth0 -j DROP >/dev/null 2>&1
      iptables -C INPUT -i eth0 -j OSAC-ADMIN-IN >/dev/null 2>&1
    ' sh "$MGMT_CIDR" "$HUB_PRIMARY_CIDR" \
        || die "The net-node administration/fabric isolation rules are absent"

    # Hub default route must be solely via the fabric net-node; no management
    # or secondary default route may remain.
    hub_default="$(hub_node_exec sh -c 'ip route show default')" \
        || die "Could not read hub default routes"
    hub_default_count="$(printf '%s\n' "$hub_default" | grep -c . || true)"
    [[ "$hub_default_count" == 1 && "$hub_default" == *"via ${HUB_FABRIC_GATEWAY} dev br-ex"* ]] \
        || die "Hub default route is not solely via fabric gateway ${HUB_FABRIC_GATEWAY} dev br-ex: ${hub_default}"
    [[ -n "$ADMIN_HUB_INTERFACE" ]] \
        || die "Hub administration interface was not resolved"
    hub_admin_ip="$(hub_node_exec sh -c '
      ip -o -4 addr show dev "$1" | grep -Fqw "$2/24" || exit 1
      ! ip route show default dev "$1" | grep -q .
    ' sh "$ADMIN_HUB_INTERFACE" "$ADMIN_HUB_ADDRESS")" \
        || die "Hub administration interface ${ADMIN_HUB_INTERFACE} lacks ${ADMIN_HUB_ADDRESS}/24 or has an admin default route"

    # The upstream router is a lab edge, not an actor on the admin network.
    router_admin_ip="$(docker exec "$CONTAINERLAB_UPSTREAM_ROUTER" sh -c \
        'ip -o -4 addr show | grep -F -- "$1" || true' sh "${ADMIN_PREFIX}." 2>/dev/null || true)"
    [[ -z "$router_admin_ip" ]] \
        || die "The upstream router is still attached to the administration network: ${router_admin_ip}"

    # Host bridge must enforce the SSH-only administration policy and must not
    # masquerade either the admin or hub-primary subnet.
    sudo iptables -C FORWARD -i "$MGMT_BRIDGE" -o "$MGMT_BRIDGE" -j OSAC-ADMIN-FWD >/dev/null 2>&1 \
        || die "Administration forwarding policy is absent on ${MGMT_BRIDGE}"
    sudo iptables -C INPUT -i "$MGMT_BRIDGE" -j OSAC-ADMIN-IN >/dev/null 2>&1 \
        || die "Administration input policy is absent on ${MGMT_BRIDGE}"
    sudo iptables -C OUTPUT -o "$MGMT_BRIDGE" -j OSAC-ADMIN-OUT >/dev/null 2>&1 \
        || die "Administration output policy is absent on ${MGMT_BRIDGE}"
    if sudo iptables -t nat -C POSTROUTING -s "$MGMT_CIDR" ! -o "$MGMT_BRIDGE" -j MASQUERADE >/dev/null 2>&1; then
        die "Administration subnet ${MGMT_CIDR} still has host masquerade"
    fi
    if sudo iptables -t nat -C POSTROUTING -s "$HUB_PRIMARY_CIDR" ! -o "$HUB_PRIMARY_BRIDGE" -j MASQUERADE >/dev/null 2>&1; then
        die "Hub primary subnet ${HUB_PRIMARY_CIDR} still has host masquerade"
    fi

    local failsafe
    failsafe="$(docker exec "$CONTAINERLAB_NET_NODE" sh -c '
      ns="$(ip netns list | awk "{print \$1; exit}")"
      [ -n "$ns" ]
      sw="$(ip -o -4 addr show | awk -v v="$1" '\''$0 ~ ("inet " v "/24") {print $2; exit}'\'')"
      [ -n "$sw" ]
      if ip netns exec "$ns" ping -I "$(ip netns exec "$ns" ip -o -4 addr show | awk "/inet 10\.200\./ {sub(/:$/,\"\",\$2); print \$2; exit}")" -c 1 -W 1 "$1" >/dev/null 2>&1; then echo reachable; else echo blocked; fi
    ' sh "$ADMIN_NETNODE_ADDRESS" 2>/dev/null || printf unknown)"
    [[ "$failsafe" == blocked ]] \
        || die "A tenant namespace reached the net-node administration address (${failsafe})"
    info "Fabric isolation verified: admin ${MGMT_CIDR} and hub primary ${HUB_PRIMARY_CIDR} are isolated from fabric ${FABRIC_SUBNET}; hub default uses net-node ${FABRIC_NETNODE_ADDRESS}."
}

bmaas_configure_host_ports() {
    local log_file="${TEMP_DIR}/bmaas-access-ports.log"
    info "Configuring the BMaaS provisioning ports through network-runner..."
    if ! (
        cd "$AAP_DIR"
        uv run --locked --group development ansible-playbook \
            --inventory "$TEMP_DIR/inventory.yml" \
            --private-key "$CUMULUS_LAB_ADMIN_KEY" \
            --ssh-extra-args \
            "-o BatchMode=yes -o IdentitiesOnly=yes -o UserKnownHostsFile=$TEMP_DIR/known_hosts -o ConnectTimeout=5" \
            "${FABRIC_DIR}/configure_bmaas_access_ports.yml"
    ) >"$log_file" 2>&1; then
        tail -n 80 "$log_file" >&2
        die "Could not configure BMaaS access ports through network-runner"
    fi
}

# Validate inputs, resolve the pinned runtime source, take the shared lab lock,
# and create the per-run temporary directories.
vlan_infra_init() {
    CLEANUP_MODE="${CLEANUP_MODE:-false}"
    VLAN_E2E_SUITE="${VLAN_E2E_SUITE:-full}"
    : "${SUITE_USES_VN:=false}"
    : "${SUITE_USES_SUBNET:=false}"
    : "${SUITE_USES_SUBNET_DHCP:=false}"
    : "${SUITE_USES_POOL:=false}"
    : "${SUITE_USES_CLI:=false}"
    : "${SUITE_USES_EXTERNAL_IP:=false}"
    : "${SUITE_USES_EXTERNAL_IP_ATTACHMENT:=false}"
    : "${SUITE_USES_NAT_GATEWAY:=false}"
    SUITE_USES_EXTERNAL_ROUTING=false
    if [[ "$SUITE_USES_EXTERNAL_IP_ATTACHMENT" == true || "$SUITE_USES_NAT_GATEWAY" == true ]]; then
        SUITE_USES_EXTERNAL_ROUTING=true
    fi

    CURRENT_BRANCH="$(git -C "$REPO_ROOT" branch --show-current)"
    if [[ "$CURRENT_BRANCH" != e2e ]]; then
        printf 'ERROR: run the VLAN E2E runners from the e2e branch; current branch is %s\n' "$CURRENT_BRANCH" >&2
        exit 1
    fi

    LAB_STATE_DIR="${REPO_ROOT}/.artifacts/agentless-net-lab"
    mkdir -p "$LAB_STATE_DIR"
    exec 9>"${LAB_STATE_DIR}/runner.lock"
    flock -n 9 || {
        printf 'ERROR: another VLAN or BMaaS E2E run is using this shared lab\n' >&2
        exit 1
    }

    if ! RUNTIME_SOURCE_INFO="$(resolve_runtime_source "$REPO_ROOT" "$IMPLEMENTATION_BRANCH_NAME")"; then
        printf 'ERROR: e2e must include local implementation branch %s\n' \
            "$IMPLEMENTATION_BRANCH_NAME" >&2
        exit 1
    fi
    mapfile -t RUNTIME_SOURCE_FIELDS <<<"$RUNTIME_SOURCE_INFO"
    RUNTIME_SOURCE_BRANCH="${RUNTIME_SOURCE_FIELDS[0]}"
    RUNTIME_SOURCE_COMMIT="${RUNTIME_SOURCE_FIELDS[1]}"
    # When the base branch advances, require its production source to remain exactly
    # represented in e2e before using that branch for images and the AAP project.
    for runtime_path in osac-aap osac-operator fulfillment-service proto osac-installer bare-metal-fulfillment-operator; do
        if ! assert_runtime_source_clean "$REPO_ROOT" "$RUNTIME_SOURCE_COMMIT" "$runtime_path"; then
            printf 'ERROR: refusing to test an unpinned runtime source tree\n' >&2
            exit 1
        fi
    done

    IMAGE_SOURCE_COMMIT="$RUNTIME_SOURCE_COMMIT"
    IMAGE_SOURCE_SHORT="${IMAGE_SOURCE_COMMIT:0:12}"
    # Callers can point the runner at images built outside it. Explicit
    # references are used as-is; only the source-pinned defaults must carry the
    # runtime revision in their tags.
    AAP_IMAGE_OVERRIDE="${AAP_IMAGE:-}"
    OPERATOR_IMAGE_OVERRIDE="${OPERATOR_IMAGE:-}"
    FULFILLMENT_IMAGE_OVERRIDE="${FULFILLMENT_IMAGE:-}"
    BMF_IMAGE_OVERRIDE="${BMF_IMAGE:-}"
    AAP_IMAGE="${AAP_IMAGE_OVERRIDE:-quay.io/ybettan/osac-aap:osac-bmaas-${IMAGE_SOURCE_SHORT}}"
    OPERATOR_IMAGE="${OPERATOR_IMAGE_OVERRIDE:-quay.io/ybettan/osac-operator:osac-bmaas-${IMAGE_SOURCE_SHORT}}"
    FULFILLMENT_IMAGE="${FULFILLMENT_IMAGE_OVERRIDE:-quay.io/ybettan/fulfillment-service:osac-bmaas-${IMAGE_SOURCE_SHORT}}"
    BMF_IMAGE="${BMF_IMAGE_OVERRIDE:-quay.io/ybettan/bare-metal-fulfillment-operator:osac-bmaas-${IMAGE_SOURCE_SHORT}}"
    OPERATOR_IMAGE_REPOSITORY="${OPERATOR_IMAGE%:*}"
    OPERATOR_IMAGE_TAG="${OPERATOR_IMAGE##*:}"
    FULFILLMENT_IMAGE_REPOSITORY="${FULFILLMENT_IMAGE%:*}"
    FULFILLMENT_IMAGE_TAG="${FULFILLMENT_IMAGE##*:}"
    BMF_IMAGE_REPOSITORY="${BMF_IMAGE%:*}"
    BMF_IMAGE_TAG="${BMF_IMAGE##*:}"
    AAP_PREFIX="${AAP_PREFIX:-${AAP_ORGANIZATION_NAME:-osac}}"
    AAP_PROJECT_NAME="${AAP_PROJECT_NAME:-${AAP_PREFIX}}"
    # AAP only executes playbooks it can clone. Pin the project to the upstream
    # project when the runtime branch leaves osac-aap untouched, and to the fork
    # branch that carries the AAP changes when it does not.
    if ! AAP_MAIN_BASE_COMMIT="$(resolve_aap_main_base "$REPO_ROOT")"; then
        die "Could not resolve the main branch of ${AAP_UPSTREAM_GIT_URI}"
    fi
    if aap_source_differs_from "$REPO_ROOT" "$AAP_MAIN_BASE_COMMIT" "$RUNTIME_SOURCE_COMMIT"; then
        AAP_PROJECT_GIT_URI="${AAP_PROJECT_GIT_URI:-${AAP_FORK_GIT_URI}}"
        AAP_PROJECT_GIT_BRANCH="${AAP_PROJECT_GIT_BRANCH:-${RUNTIME_SOURCE_BRANCH}}"
        AAP_PROJECT_EXPECTED_REVISION="${AAP_PROJECT_EXPECTED_REVISION:-${RUNTIME_SOURCE_COMMIT}}"
        info "AAP project follows the runtime branch because osac-aap differs from ${AAP_MAIN_BASE_COMMIT:0:12}."
    else
        AAP_PROJECT_GIT_URI="${AAP_PROJECT_GIT_URI:-${AAP_UPSTREAM_GIT_URI}}"
        AAP_PROJECT_GIT_BRANCH="${AAP_PROJECT_GIT_BRANCH:-${AAP_MAIN_BASE_COMMIT}}"
        AAP_PROJECT_EXPECTED_REVISION="${AAP_PROJECT_EXPECTED_REVISION:-${AAP_MAIN_BASE_COMMIT}}"
        info "AAP project follows ${AAP_UPSTREAM_GIT_URI} because the runtime branch leaves osac-aap untouched."
    fi
    info "AAP project source: ${AAP_PROJECT_GIT_URI}@${AAP_PROJECT_GIT_BRANCH} (expected revision ${AAP_PROJECT_EXPECTED_REVISION:0:12})."

    if [[ "$CLEANUP_MODE" == true ]]; then
        for tool in virsh oc helm go jq python3 awk sed grep sort cut sleep ssh-keygen base64 grpcurl docker sudo ssh stat tr flock ip; do
            require_cmd "$tool"
        done
    else
        for tool in cluster-tool virsh oc helm go jq python3 awk sed grep sort cut sleep make ssh-keygen base64 grpcurl docker sudo ssh uv stat tr flock ip; do
            require_cmd "$tool"
        done
        require_cmd "$CONTAINER_TOOL"
        require_cmd "$CONTAINERLAB"
    fi
    [[ -f "$CONTAINERLAB_TOPOLOGY" ]] || die "Containerlab topology is missing: $CONTAINERLAB_TOPOLOGY"
    [[ -f "$CONTAINERLAB_INVENTORY" ]] || die "Containerlab inventory is missing: $CONTAINERLAB_INVENTORY"
    [[ -f "$CONTAINERLAB_CONFIGURE_PLAYBOOK" ]] || die "Containerlab trunk playbook is missing: $CONTAINERLAB_CONFIGURE_PLAYBOOK"
    [[ -f "$AAP_JOBS_HELPER" ]] || die "AAP job helper is missing: $AAP_JOBS_HELPER"
    if [[ "$SUITE_USES_SUBNET_DHCP" == true && "$VLAN_E2E_DEBUG" == true ]]; then
        require_cmd tcpdump
        require_cmd nsenter
    fi
    [[ -n "$CURRENT_BRANCH" ]] || die "Could not determine the current Git branch"
    [[ "$OSAC_INSTALL_MODE" == auto || "$OSAC_INSTALL_MODE" == install || "$OSAC_INSTALL_MODE" == upgrade ]] \
        || die "OSAC_INSTALL_MODE must be auto, install, or upgrade"
    [[ "$VLAN_E2E_DEBUG" == true || "$VLAN_E2E_DEBUG" == false ]] \
        || die "VLAN_E2E_DEBUG must be true or false"
    [[ "$VLAN_E2E_TAKE_OWNERSHIP" == true || "$VLAN_E2E_TAKE_OWNERSHIP" == false ]] \
        || die "VLAN_E2E_TAKE_OWNERSHIP must be true or false"
    [[ "$VLAN_E2E_REUSE_INFRA" == true || "$VLAN_E2E_REUSE_INFRA" == false ]] \
        || die "VLAN_E2E_REUSE_INFRA must be true or false"
    [[ "$VLAN_E2E_CAAS_LAB" == true || "$VLAN_E2E_CAAS_LAB" == false ]] \
        || die "VLAN_E2E_CAAS_LAB must be true or false"
    if [[ "$VLAN_E2E_CAAS_LAB" == true ]]; then
        [[ "$OSAC_PROFILE" == agentless-lab || "$OSAC_PROFILE" == caas-ci ]] \
            || die "The shared AgentlessNet lab requires OSAC_PROFILE=agentless-lab; got ${OSAC_PROFILE}"
        [[ -f "$CAAS_VALUES_FILE" ]] \
            || die "The CaaS lab values overlay is missing: ${CAAS_VALUES_FILE}"
        [[ "$CAAS_WORKER_INSTANCE_TYPE" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
            || die "CAAS_WORKER_INSTANCE_TYPE must be a DNS label"
    fi
    if [[ "$CLEANUP_MODE" != true ]]; then
        [[ "$CUMULUS_VERSION" =~ ^5\.[0-9]+\.[0-9]+$ ]] \
            || die "CUMULUS_VERSION must be an exact Cumulus release such as 5.16.5"
        [[ "$CUMULUS_VX_IMAGE" =~ ^[A-Za-z0-9._/-]+:[A-Za-z0-9._-]+$ ]] \
            || die "CUMULUS_VX_IMAGE must be an explicit image reference with a version tag"
        [[ "${CUMULUS_VX_IMAGE##*:}" == "$CUMULUS_VERSION" ]] \
            || die "CUMULUS_VX_IMAGE tag must match CUMULUS_VERSION"
    fi
    [[ "$CUMULUS_LAB_ADMIN_KEY" =~ ^/[A-Za-z0-9_./-]+$ ]] \
        || die "CUMULUS_LAB_ADMIN_KEY must be an absolute path with safe path characters"
    if [[ "$CLEANUP_MODE" != true && -n "$CUMULUS_IMAGE_PROVENANCE_FILE" ]]; then
        [[ "$CUMULUS_IMAGE_PROVENANCE_FILE" =~ ^/[A-Za-z0-9_./-]+$ && -f "$CUMULUS_IMAGE_PROVENANCE_FILE" ]] \
            || die "CUMULUS_IMAGE_PROVENANCE_FILE must name an existing file with a safe absolute path"
    fi
    if [[ "$CLEANUP_MODE" != true && -n "$VLAN_E2E_RUN_DIR" ]]; then
        [[ "$VLAN_E2E_RUN_DIR" =~ ^/[A-Za-z0-9_./-]+$ ]] \
            || die "VLAN_E2E_RUN_DIR must be an absolute path with safe path characters"
        [[ ! -e "$VLAN_E2E_RUN_DIR" && ! -L "$VLAN_E2E_RUN_DIR" ]] \
            || die "VLAN_E2E_RUN_DIR already exists; refusing to overwrite it"
    fi
    if [[ "$CLEANUP_MODE" != true ]]; then
        if ! CUMULUS_IMAGE_ID="$(docker image inspect --format '{{.Id}}' "$CUMULUS_VX_IMAGE")"; then
            die "CUMULUS_VX_IMAGE is not available in the local Docker image store: $CUMULUS_VX_IMAGE"
        fi
        CUMULUS_IMAGE_VENDOR="$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.vendor"}}' "$CUMULUS_VX_IMAGE")" \
            || die "Could not inspect the Boxen vendor label for CUMULUS_VX_IMAGE"
        [[ "$CUMULUS_IMAGE_VENDOR" == Boxen ]] \
            || die "CUMULUS_VX_IMAGE is not a Boxen-packaged image"
    fi
    if [[ "$CLEANUP_MODE" != true && "$SUITE_USES_SUBNET_DHCP" == true \
        && "$VLAN_E2E_DEBUG" == true && -n "$VLAN_E2E_ARTIFACT_DIR" ]]; then
        [[ "$VLAN_E2E_ARTIFACT_DIR" =~ ^/[A-Za-z0-9_./-]+$ ]] \
            || die "VLAN_E2E_ARTIFACT_DIR must be an absolute path with safe path characters"
    fi
    if [[ "$CLEANUP_MODE" != true ]]; then
        local -a runtime_image_names=(AAP_IMAGE OPERATOR_IMAGE FULFILLMENT_IMAGE BMF_IMAGE)
        local runtime_image_name runtime_image override_name
        for runtime_image_name in "${runtime_image_names[@]}"; do
            override_name="${runtime_image_name}_OVERRIDE"
            runtime_image="${!runtime_image_name}"
            [[ "$runtime_image" =~ ^[A-Za-z0-9._-]+(:[0-9]+)?/[A-Za-z0-9._/-]+:[A-Za-z0-9._-]+$ ]] \
                || die "${runtime_image_name} must be a registry/repository:tag reference: ${runtime_image}"
            # Callers replacing an image keep control of its tag; only the
            # source-pinned defaults must identify the runtime revision.
            [[ -n "${!override_name}" ]] && continue
            [[ "${runtime_image##*:}" == *-"$IMAGE_SOURCE_SHORT" ]] \
                || die "Runtime image tag must end in the selected source revision ${IMAGE_SOURCE_SHORT}: ${runtime_image}"
        done
        [[ "$REUSE_PREBUILT_OSAC_IMAGES" == auto || "$REUSE_PREBUILT_OSAC_IMAGES" == true \
            || "$REUSE_PREBUILT_OSAC_IMAGES" == false ]] \
            || die "REUSE_PREBUILT_OSAC_IMAGES must be auto, true, or false"
        [[ "$VLAN_E2E_VERIFY_IMAGE_PULL" == true || "$VLAN_E2E_VERIFY_IMAGE_PULL" == false ]] \
            || die "VLAN_E2E_VERIFY_IMAGE_PULL must be true or false"
    fi
    [[ "$AAP_PROJECT_GIT_URI" =~ ^https://[A-Za-z0-9._/-]+$ ]] \
        || die "AAP_PROJECT_GIT_URI must be an HTTPS Git URL"
    [[ "$AAP_PROJECT_GIT_BRANCH" =~ ^[A-Za-z0-9._/-]+$ ]] \
        || die "AAP_PROJECT_GIT_BRANCH contains unsupported characters"
    [[ "$AAP_PROJECT_EXPECTED_REVISION" =~ ^[0-9a-f]{40}$ ]] \
        || die "AAP_PROJECT_EXPECTED_REVISION must be a full lowercase Git commit SHA"
    if ! git -C "$REPO_ROOT" cat-file -e "${AAP_PROJECT_EXPECTED_REVISION}^{commit}" 2>/dev/null; then
        die "AAP_PROJECT_EXPECTED_REVISION must name a commit in the local checkout: ${AAP_PROJECT_EXPECTED_REVISION}"
    fi
    [[ "$AAP_PROJECT_GIT_BRANCH" == "$AAP_PROJECT_EXPECTED_REVISION" \
        || "$AAP_PROJECT_GIT_BRANCH" == "$RUNTIME_SOURCE_BRANCH" ]] \
        || die "AAP_PROJECT_GIT_BRANCH must be the selected source branch ${RUNTIME_SOURCE_BRANCH} or its pinned commit"
    if [[ "$AAP_PROJECT_GIT_URI" == "$AAP_UPSTREAM_GIT_URI" ]] \
        && aap_source_differs_from "$REPO_ROOT" "$AAP_PROJECT_EXPECTED_REVISION" "$RUNTIME_SOURCE_COMMIT"; then
        die "AAP_PROJECT_GIT_URI points at the upstream project but osac-aap differs from ${AAP_PROJECT_EXPECTED_REVISION}; use the branch that carries the AAP changes"
    fi
    [[ "$AAP_JOB_TIMEOUT" =~ ^[0-9]+$ ]] \
        && ((10#$AAP_JOB_TIMEOUT >= 60 && 10#$AAP_JOB_TIMEOUT <= 7200)) \
        || die "AAP_JOB_TIMEOUT must be between 60 and 7200 seconds"
    [[ "$AGENTLESS_NET_STATE_FILE" =~ ^/[A-Za-z0-9_./-]+$ ]] \
        || die "AGENTLESS_NET_STATE_FILE must be an absolute path with safe path characters"
    [[ "$OSAC_NAMESPACE" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
        || die "OSAC_NAMESPACE must be a DNS label"
    if [[ "$SUITE_USES_VN" == true ]]; then
        [[ "$VIRTUAL_NETWORK_NAME" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
            || die "VIRTUAL_NETWORK_NAME must be a DNS label"
    fi
    if [[ "$SUITE_USES_CLI" == true ]]; then
        [[ "$OSAC_TENANT" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
            || die "OSAC_TENANT must be a DNS label"
    fi
    if [[ "$SUITE_USES_EXTERNAL_IP" == true ]]; then
        [[ "$EXTERNAL_IP_ONE_NAME" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ \
            && "$EXTERNAL_IP_TWO_NAME" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ \
            && "$EXTERNAL_IP_ONE_NAME" != "$EXTERNAL_IP_TWO_NAME" ]] \
            || die "ExternalIP test names must be distinct DNS labels"
    fi
    if [[ "$VLAN_E2E_SUITE" == full ]]; then
        [[ "$PEER_VIRTUAL_NETWORK_NAME" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
            || die "PEER_VIRTUAL_NETWORK_NAME must be a DNS label"
    fi
    if [[ "$SUITE_USES_SUBNET_DHCP" == true ]]; then
        [[ "$AAP_PREFIX" == osac && "$AAP_PROJECT_NAME" == osac ]] \
            || die "BMaaS attachment E2E requires the osac AAP project and job-template prefix"
        [[ "$SUBNET_ONE_NAME" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
            || die "SUBNET_ONE_NAME must be a DNS label"
        [[ "$SUBNET_TWO_NAME" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
            || die "SUBNET_TWO_NAME must be a DNS label"
        [[ "$SUBNET_THREE_NAME" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] \
            || die "SUBNET_THREE_NAME must be a DNS label"
        [[ "$SUBNET_ONE_NAME" != "$SUBNET_TWO_NAME" && "$SUBNET_ONE_NAME" != "$SUBNET_THREE_NAME" \
            && "$SUBNET_TWO_NAME" != "$SUBNET_THREE_NAME" ]] \
            || die "All test Subnet names must be different"
    fi
    if [[ "$SUITE_USES_VN" == true ]]; then
        SUBNET_CIDR_ARGUMENTS=("" "" "")
        if [[ "$SUITE_USES_SUBNET_DHCP" == true ]]; then
            SUBNET_CIDR_ARGUMENTS=(
                "$SUBNET_ONE_IPV4_CIDR"
                "$SUBNET_TWO_IPV4_CIDR"
                "$SUBNET_THREE_IPV4_CIDR"
            )
        fi
        python3 - "$VIRTUAL_NETWORK_IPV4_CIDR" "${SUBNET_CIDR_ARGUMENTS[@]}" <<'PY'
import ipaddress
import sys

parent = ipaddress.ip_network(sys.argv[1], strict=True)
if not isinstance(parent, ipaddress.IPv4Network) or str(parent) != sys.argv[1]:
    raise SystemExit("VIRTUAL_NETWORK_IPV4_CIDR must be a canonical IPv4 CIDR")
children = []
for label, value in zip(("SUBNET_ONE_IPV4_CIDR", "SUBNET_TWO_IPV4_CIDR", "SUBNET_THREE_IPV4_CIDR"), sys.argv[2:]):
    if not value:
        continue
    network = ipaddress.ip_network(value, strict=True)
    if not isinstance(network, ipaddress.IPv4Network) or str(network) != value or network.prefixlen > 26:
        raise SystemExit(f"{label} must be a canonical IPv4 CIDR with prefix length /26 or shorter")
    if not network.subnet_of(parent):
        raise SystemExit(f"{label} must be contained by VIRTUAL_NETWORK_IPV4_CIDR")
    children.append((label, network))
if len(children) == 2 and children[0][1].overlaps(children[1][1]):
    raise SystemExit("SUBNET_ONE_IPV4_CIDR and SUBNET_TWO_IPV4_CIDR must not overlap")
PY
    fi
    assert_provider_schema_v1 || die "AgentlessNet must use the network-manager-api-id-v1 SQLite contract"
    TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/osac-6752-vlan-e2e.XXXXXX")"
    BASELINE_STATE_FILE="${TEMP_DIR}/baseline-state.json"
    CURRENT_STATE_FILE="${TEMP_DIR}/current-state.json"
    SWITCH_MANIFEST_FILE="${TEMP_DIR}/switches.json"
    if [[ -n "$VLAN_E2E_RUN_DIR" && "$CLEANUP_MODE" != true ]]; then
        mkdir -m 0700 -- "$VLAN_E2E_RUN_DIR"
        RUN_DIR_CREATED=true
    fi
    if [[ "$CLEANUP_MODE" != true && "$SUITE_USES_SUBNET_DHCP" == true \
        && "$VLAN_E2E_DEBUG" == true ]]; then
        if [[ -z "$VLAN_E2E_ARTIFACT_DIR" ]]; then
            DEBUG_ARTIFACT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/osac-6752-dhcp-debug.XXXXXX")"
            DEBUG_ARTIFACT_DIR_GENERATED=true
        else
            [[ ! -e "$VLAN_E2E_ARTIFACT_DIR" && ! -L "$VLAN_E2E_ARTIFACT_DIR" ]] \
                || die "VLAN_E2E_ARTIFACT_DIR already exists; refusing to overwrite it"
            mkdir -m 0700 -- "$VLAN_E2E_ARTIFACT_DIR"
            DEBUG_ARTIFACT_DIR="$VLAN_E2E_ARTIFACT_DIR"
        fi
        chmod 0700 "$DEBUG_ARTIFACT_DIR"
        info "Opt-in DHCP traces and logs will be saved to ${DEBUG_ARTIFACT_DIR}"
    fi
    if [[ -z "$CLI_BIN" ]]; then
        CLI_BIN="$(mktemp "${TMPDIR:-/tmp}/osac-6752-cli.XXXXXX")"
        GENERATED_CLI_BIN=true
    fi
    if [[ -z "$CLI_CONFIG_DIR" ]]; then
        CLI_CONFIG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/osac-6752-cli-config.XXXXXX")"
        GENERATED_CLI_CONFIG=true
    fi
    if [[ "$GENERATED_CLI_CONFIG" == true ]]; then
        # The disposable CLI config uses its file-backed secret store. Avoid a
        # headless runner's D-Bus keyring probe hanging CLI startup.
        export DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent"
    fi
}

# Run the idempotent infrastructure stages 1-4 plus the tenant and bootstrap
# pool prerequisites. Existing clusters and OSAC releases are reused.
vlan_infra_up() {
# Step 1: deploy or reuse the SNO with cluster-tool.
step "STEP 1 OF 5: Deploying or reusing the SNO cluster"
if ! cluster-tool servers 2>/dev/null | awk 'NR > 2 && $1 == "local" { found = 1 } END { exit !found }'; then
    die "cluster-tool is not configured for the local development host"
fi

if VM_STATE="$(virsh domstate "$MGMT_VM_NAME" 2>/dev/null)"; then
    case "$VM_STATE" in
        running)
            info "Reusing the running SNO VM ${MGMT_VM_NAME}"
            ;;
        paused)
            info "Resuming the paused SNO VM ${MGMT_VM_NAME}"
            virsh resume "$MGMT_VM_NAME" >/dev/null \
                || die "Could not resume the paused SNO VM ${MGMT_VM_NAME}"
            ;;
        "shut off")
            info "Starting the existing SNO VM ${MGMT_VM_NAME}"
            virsh start "$MGMT_VM_NAME" >/dev/null \
                || die "Could not start the existing SNO VM ${MGMT_VM_NAME}"
            ;;
        *) die "SNO VM ${MGMT_VM_NAME} is in unsupported state ${VM_STATE}" ;;
    esac
elif virsh dominfo "$MGMT_VM_NAME" >/dev/null 2>&1; then
    die "SNO VM ${MGMT_VM_NAME} exists but its state could not be read"
else
    [[ -f "$PULL_SECRET" ]] || die "Pull secret not found: ${PULL_SECRET}"
    FLAVORS="$(cluster-tool flavors 2>/dev/null || true)"
    if ! grep -Fq "$SNO_FLAVOR" <<<"$FLAVORS"; then
        info "Pulling SNO snapshot ${SNO_IMAGE}..."
        cluster-tool pull "$SNO_IMAGE"
    fi
    info "Booting SNO snapshot ${SNO_FLAVOR} as ${MGMT_CLONE_NAME}..."
    cluster-tool boot --flavor "$SNO_FLAVOR" --name "$MGMT_CLONE_NAME" --pull-secret "$PULL_SECRET"
fi

info "Waiting for the OpenShift API and node in ${MGMT_CLONE_NAME}..."
api_ready=false
for ((attempt = 1; attempt <= 180; attempt++)); do
    if oc get nodes >/dev/null 2>&1; then
        api_ready=true
        break
    fi
    sleep 10
done
[[ "$api_ready" == true ]] || die "OpenShift API did not become available"
oc wait nodes --all --for=condition=Ready --timeout=20m >/dev/null

bmaas_activate_ironic

# Step 2: prepare source-matched images and deploy or reuse OSAC.
# ExternalIP capacity behavior and migration 125 ship in the Fulfillment image.
step "STEP 2 OF 5: Deploying OSAC with source-pinned images"
REUSE_IMAGES=false
if [[ "$REUSE_PREBUILT_OSAC_IMAGES" == true ]]; then
    REUSE_IMAGES=true
elif [[ "$REUSE_PREBUILT_OSAC_IMAGES" == auto ]] \
    && "$CONTAINER_TOOL" image inspect "$AAP_IMAGE" >/dev/null 2>&1 \
    && "$CONTAINER_TOOL" image inspect "$OPERATOR_IMAGE" >/dev/null 2>&1 \
    && "$CONTAINER_TOOL" image inspect "$FULFILLMENT_IMAGE" >/dev/null 2>&1 \
    && "$CONTAINER_TOOL" image inspect "$BMF_IMAGE" >/dev/null 2>&1; then
    REUSE_IMAGES=true
elif [[ "$REUSE_PREBUILT_OSAC_IMAGES" == auto ]] \
    && "$CONTAINER_TOOL" pull "$AAP_IMAGE" >/dev/null 2>&1 \
    && "$CONTAINER_TOOL" pull "$OPERATOR_IMAGE" >/dev/null 2>&1 \
    && "$CONTAINER_TOOL" pull "$FULFILLMENT_IMAGE" >/dev/null 2>&1 \
    && "$CONTAINER_TOOL" pull "$BMF_IMAGE" >/dev/null 2>&1; then
    REUSE_IMAGES=true
fi
if [[ "$REUSE_IMAGES" == true ]]; then
    info "Reusing prebuilt images for source revision ${IMAGE_SOURCE_SHORT}:"
    info "  AAP ${AAP_IMAGE}"
    info "  operator ${OPERATOR_IMAGE}"
    info "  Fulfillment ${FULFILLMENT_IMAGE}"
    info "  BMF ${BMF_IMAGE}"
    "$CONTAINER_TOOL" image inspect "$AAP_IMAGE" >/dev/null 2>&1 \
        || die "Prebuilt AAP image is not available locally: ${AAP_IMAGE}"
    "$CONTAINER_TOOL" image inspect "$OPERATOR_IMAGE" >/dev/null 2>&1 \
        || die "Prebuilt OSAC operator image is not available locally: ${OPERATOR_IMAGE}"
    "$CONTAINER_TOOL" image inspect "$FULFILLMENT_IMAGE" >/dev/null 2>&1 \
        || die "Prebuilt Fulfillment image is not available locally: ${FULFILLMENT_IMAGE}"
    "$CONTAINER_TOOL" image inspect "$BMF_IMAGE" >/dev/null 2>&1 \
        || die "Prebuilt BMF image is not available locally: ${BMF_IMAGE}"
    if [[ "$VLAN_E2E_VERIFY_IMAGE_PULL" == true ]]; then
        # The cluster pulls from the registry, not from this host's store.
        # Verify every reused reference resolves remotely so a local-only tag
        # fails here instead of waiting for a Helm rollout to time out.
        local runtime_image
        for runtime_image in "$AAP_IMAGE" "$OPERATOR_IMAGE" "$FULFILLMENT_IMAGE" "$BMF_IMAGE"; do
            "$CONTAINER_TOOL" pull -q "$runtime_image" >/dev/null 2>&1 \
                || die "Image ${runtime_image} is not pullable from its registry; push it or select a published reference"
        done
    fi
else
    local runtime_image_name override_name
    for runtime_image_name in AAP_IMAGE OPERATOR_IMAGE FULFILLMENT_IMAGE BMF_IMAGE; do
        override_name="${runtime_image_name}_OVERRIDE"
        [[ -z "${!override_name}" ]] \
            || die "Caller-provided ${runtime_image_name} is unavailable locally and could not be pulled: ${!runtime_image_name}"
    done
    info "Building and pushing images for source revision ${IMAGE_SOURCE_SHORT}."
    if ! "$CONTAINER_TOOL" login --get-login quay.io >/dev/null 2>&1; then
        die "No saved ${CONTAINER_TOOL} login for quay.io; authenticate before building the custom images"
    fi
    AAP_BUILD_LOG="${TEMP_DIR}/aap-image-build.log"
    OPERATOR_BUILD_LOG="${TEMP_DIR}/operator-image-build.log"
    FULFILLMENT_BUILD_LOG="${TEMP_DIR}/fulfillment-image-build.log"
    BMF_BUILD_LOG="${TEMP_DIR}/bmf-image-build.log"
    # ansible-builder creates the execution-environment context directories.
    # Under the runner's 077 umask they land 0700 and the non-root execution
    # environment user cannot load collection plugins from them, so build the
    # images with the permissions a CI build would produce.
    umask 022
    info "Building AAP, OSAC operator, Fulfillment, and BMF images in parallel..."
    make -C "$AAP_DIR" execution-environment-build \
        "IMG=${AAP_IMAGE}" "CONTAINER_TOOL=${CONTAINER_TOOL}" >"$AAP_BUILD_LOG" 2>&1 &
    AAP_BUILD_PID=$!
    make -C "${REPO_ROOT}/osac-operator" image-build \
        "IMG=${OPERATOR_IMAGE}" "CONTAINER_TOOL=${CONTAINER_TOOL}" >"$OPERATOR_BUILD_LOG" 2>&1 &
    OPERATOR_BUILD_PID=$!
    make -C "${REPO_ROOT}/fulfillment-service" image-build \
        "IMG=${FULFILLMENT_IMAGE}" "CONTAINER_TOOL=${CONTAINER_TOOL}" >"$FULFILLMENT_BUILD_LOG" 2>&1 &
    FULFILLMENT_BUILD_PID=$!
    make -C "${REPO_ROOT}/bare-metal-fulfillment-operator" image-build \
        "IMG=${BMF_IMAGE}" "CONTAINER_TOOL=${CONTAINER_TOOL}" >"$BMF_BUILD_LOG" 2>&1 &
    BMF_BUILD_PID=$!
    AAP_BUILD_STATUS=0
    OPERATOR_BUILD_STATUS=0
    FULFILLMENT_BUILD_STATUS=0
    wait "$AAP_BUILD_PID" || AAP_BUILD_STATUS=$?
    wait "$OPERATOR_BUILD_PID" || OPERATOR_BUILD_STATUS=$?
    wait "$FULFILLMENT_BUILD_PID" || FULFILLMENT_BUILD_STATUS=$?
    BMF_BUILD_STATUS=0
    wait "$BMF_BUILD_PID" || BMF_BUILD_STATUS=$?
    if [[ "$AAP_BUILD_STATUS" != 0 || "$OPERATOR_BUILD_STATUS" != 0 \
        || "$FULFILLMENT_BUILD_STATUS" != 0 || "$BMF_BUILD_STATUS" != 0 ]]; then
        if [[ "$AAP_BUILD_STATUS" != 0 ]]; then
            tail -n 80 "$AAP_BUILD_LOG" >&2
        fi
        if [[ "$OPERATOR_BUILD_STATUS" != 0 ]]; then
            tail -n 80 "$OPERATOR_BUILD_LOG" >&2
        fi
        if [[ "$FULFILLMENT_BUILD_STATUS" != 0 ]]; then
            tail -n 80 "$FULFILLMENT_BUILD_LOG" >&2
        fi
        if [[ "$BMF_BUILD_STATUS" != 0 ]]; then
            tail -n 80 "$BMF_BUILD_LOG" >&2
        fi
        die "Image build failed (AAP ${AAP_BUILD_STATUS}, operator ${OPERATOR_BUILD_STATUS}, Fulfillment ${FULFILLMENT_BUILD_STATUS}, BMF ${BMF_BUILD_STATUS})"
    fi
    info "All four images built successfully; pushing them to Quay..."
    make -C "$AAP_DIR" execution-environment-push \
        "IMG=${AAP_IMAGE}" "CONTAINER_TOOL=${CONTAINER_TOOL}"
    make -C "${REPO_ROOT}/osac-operator" image-push \
        "IMG=${OPERATOR_IMAGE}" "CONTAINER_TOOL=${CONTAINER_TOOL}"
    make -C "${REPO_ROOT}/fulfillment-service" image-push \
        "IMG=${FULFILLMENT_IMAGE}" "CONTAINER_TOOL=${CONTAINER_TOOL}"
    make -C "${REPO_ROOT}/bare-metal-fulfillment-operator" image-push \
        "IMG=${BMF_IMAGE}" "CONTAINER_TOOL=${CONTAINER_TOOL}"
    umask 077
fi

# Phase 2 continues with the idempotent OSAC install or upgrade.
OVERLAY_FILE="${INSTALLER_DIR}/values/agentless-net-stub.yaml"
[[ -f "$OVERLAY_FILE" ]] || die "AgentlessNet VirtualNetwork/Subnet overlay is missing: ${OVERLAY_FILE}"
if [[ "$VLAN_E2E_CAAS_LAB" == true ]]; then
    # The CaaS lab is a provider-networking deployment with its own services
    # and address plan. The BMaaS-only stub overlay would replace the installed
    # tenant list and service set, so it is not applied here.
    [[ -f "$CAAS_VALUES_FILE" ]] \
        || die "The CaaS lab values overlay is missing: ${CAAS_VALUES_FILE}"
    OVERLAY_ARGS="-f ${CAAS_VALUES_FILE}"
else
    OVERLAY_ARGS="-f ${OVERLAY_FILE}"
fi
if [[ -n "$VLAN_E2E_EXTRA_VALUES_FILE" ]]; then
    [[ -f "$VLAN_E2E_EXTRA_VALUES_FILE" && ! -L "$VLAN_E2E_EXTRA_VALUES_FILE" ]] \
        || die "VLAN_E2E_EXTRA_VALUES_FILE must name an existing regular file"
    [[ "$(stat -c '%a' "$VLAN_E2E_EXTRA_VALUES_FILE")" == 600 ]] \
        || die "VLAN_E2E_EXTRA_VALUES_FILE must be readable only by its owner (mode 0600)"
    OVERLAY_ARGS+=" -f ${VLAN_E2E_EXTRA_VALUES_FILE}"
fi
CLUSTER_DOMAIN="$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')"
[[ -n "$CLUSTER_DOMAIN" ]] || die "Could not read the OpenShift cluster domain"
OIDC_ISSUER_URL="https://keycloak-keycloak.${CLUSTER_DOMAIN}/realms/osac"
# The BMaaS suite needs the same published provisioning templates as CI.
EXTRA_HELM_ARGS="${OVERLAY_ARGS} --set-string aap.bootstrap.image=${AAP_IMAGE} --set-string aap.configAsCode.eeImage=${AAP_IMAGE} --set-string aap.configAsCode.projectGitUri=${AAP_PROJECT_GIT_URI} --set-string aap.configAsCode.projectGitBranch=${AAP_PROJECT_GIT_BRANCH} --set-string operator.image.repository=${OPERATOR_IMAGE_REPOSITORY} --set-string operator.image.tag=${OPERATOR_IMAGE_TAG} --set-string service.images.service.repository=${FULFILLMENT_IMAGE_REPOSITORY} --set-string service.images.service.tag=${FULFILLMENT_IMAGE_TAG} --set-string bmf.image.repository=${BMF_IMAGE_REPOSITORY} --set-string bmf.image.tag=${BMF_IMAGE_TAG} --set service.eventPublisher.enabled=true --set aap.instanceGroups.publishTemplates.enabled=true"
INFRA_HELM_ARGS=""
if [[ "$VLAN_E2E_TAKE_OWNERSHIP" == true ]]; then
    EXTRA_HELM_ARGS+=" --take-ownership"
    INFRA_HELM_ARGS="--take-ownership"
fi
EXISTING_OSAC_RELEASE="$(helm list -n "$OSAC_NAMESPACE" --filter '^osac$' --short)"
PREVIOUS_DEPLOYMENT_SETTINGS="{}"
OSAC_DEPLOYMENT_NEEDED=true
if [[ "$VLAN_E2E_CAAS_LAB" == true ]]; then
    EXPECTED_DEPLOYMENT_SETTINGS="$(jq -ncS \
        --arg ee "$AAP_IMAGE" \
        --arg project_uri "$AAP_PROJECT_GIT_URI" \
        --arg project_branch "$AAP_PROJECT_GIT_BRANCH" \
        --arg operator_repository "$OPERATOR_IMAGE_REPOSITORY" \
        --arg operator_tag "$OPERATOR_IMAGE_TAG" \
        --arg fulfillment_repository "$FULFILLMENT_IMAGE_REPOSITORY" \
        --arg fulfillment_tag "$FULFILLMENT_IMAGE_TAG" \
        --arg bmf_repository "$BMF_IMAGE_REPOSITORY" \
        --arg bmf_tag "$BMF_IMAGE_TAG" \
        --arg state_file "$AGENTLESS_NET_STATE_FILE" \
        '{aap:{bootstrapImage:$ee,eeImage:$ee,projectGitUri:$project_uri,projectGitBranch:$project_branch,
            publishTemplatesEnabled:true,
            stateFile:$state_file},
          operator:{image:{repository:$operator_repository,tag:$operator_tag}},
          fulfillment:{image:{repository:$fulfillment_repository,tag:$fulfillment_tag}},
          bmf:{image:{repository:$bmf_repository,tag:$bmf_tag},replicaCount:1,
            metal3Enabled:true,metal3Namespace:"host-inventory"},
          service:{eventPublisherEnabled:true,caasEnabled:true,vmaasEnabled:false,bmaasEnabled:true},
          networking:{fabricManager:"agentless_net",k8sManager:"",provisioningEnabled:true,
            addressPlan:{overlay:0,fabric:0.75,lbVip:0.25}}}')"
else
    EXPECTED_DEPLOYMENT_SETTINGS="$(jq -ncS \
        --arg ee "$AAP_IMAGE" \
        --arg project_uri "$AAP_PROJECT_GIT_URI" \
        --arg project_branch "$AAP_PROJECT_GIT_BRANCH" \
        --arg operator_repository "$OPERATOR_IMAGE_REPOSITORY" \
        --arg operator_tag "$OPERATOR_IMAGE_TAG" \
        --arg fulfillment_repository "$FULFILLMENT_IMAGE_REPOSITORY" \
        --arg fulfillment_tag "$FULFILLMENT_IMAGE_TAG" \
        --arg bmf_repository "$BMF_IMAGE_REPOSITORY" \
        --arg bmf_tag "$BMF_IMAGE_TAG" \
        --arg state_file "$AGENTLESS_NET_STATE_FILE" \
        '{aap:{bootstrapImage:$ee,eeImage:$ee,projectGitUri:$project_uri,projectGitBranch:$project_branch,
            publishTemplatesEnabled:true,
            stateFile:$state_file},
          operator:{image:{repository:$operator_repository,tag:$operator_tag}},
          fulfillment:{image:{repository:$fulfillment_repository,tag:$fulfillment_tag}},
          bmf:{image:{repository:$bmf_repository,tag:$bmf_tag},replicaCount:1,
            metal3Enabled:true,metal3Namespace:"host-inventory"},
          service:{eventPublisherEnabled:true,caasEnabled:false,vmaasEnabled:false,bmaasEnabled:true},
          networking:{fabricManager:"agentless_net",k8sManager:"",provisioningEnabled:true,
            addressPlan:{overlay:0,fabric:1,lbVip:0}}}')"
fi
if [[ -n "$EXISTING_OSAC_RELEASE" ]]; then
    PREVIOUS_DEPLOYMENT_SETTINGS="$(deployment_settings)" \
        || die "Could not capture the existing AAP and networking values"
    if [[ "$VLAN_E2E_CAAS_LAB" == true ]]; then
        # The installed NetworkClass address plan is immutable. Converting a
        # BMaaS-only lab in place would leave CaaS without a guest ingress
        # range, so refuse and require a lab installed for CaaS.
        jq -e '(.service.caasEnabled == true)
            and (.networking.provisioningEnabled == true)
            and ((.networking.addressPlan.lbVip // 0) > 0)' \
            <<<"$PREVIOUS_DEPLOYMENT_SETTINGS" >/dev/null \
            || die "The existing OSAC release in ${OSAC_NAMESPACE} is not a CaaS lab (CaaS disabled, provider networking disabled, or no guest VIP range); refusing to convert it in place. Install into a fresh lab or uninstall it first."
    fi
    if [[ "$OSAC_INSTALL_MODE" == auto && -z "$VLAN_E2E_EXTRA_VALUES_FILE" ]] \
        && [[ "$(jq -cS . <<<"$PREVIOUS_DEPLOYMENT_SETTINGS")" == "$EXPECTED_DEPLOYMENT_SETTINGS" ]]; then
        OSAC_DEPLOYMENT_NEEDED=false
        info "The existing OSAC release already matches the implementation-branch deployment settings."
    else
        prepare_upgrade_values
    fi
fi
if [[ "$OSAC_INSTALL_MODE" == install && -n "$EXISTING_OSAC_RELEASE" ]]; then
    die "OSAC_INSTALL_MODE=install but an OSAC release already exists; use auto or upgrade"
fi
if [[ "$OSAC_INSTALL_MODE" == upgrade && -z "$EXISTING_OSAC_RELEASE" ]]; then
    die "OSAC_INSTALL_MODE=upgrade but no OSAC release exists"
fi

if [[ -n "$EXISTING_OSAC_RELEASE" \
    && "$OSAC_DEPLOYMENT_NEEDED" == true ]]; then
    # The Helm publisher hook runs during upgrade, before Step 4. On an
    # existing AAP instance, sync its project and EE first so the hook uses
    # the source-pinned image and role metadata.
    info "Synchronizing AAP before BMaaS template publication..."
    AAP_API_CA_FILE="$TEMP_DIR/aap-api-ca.pem"
    prepare_aap_ca_bundle
    sync_aap_project_revision
    configure_aap_execution_environment
fi

if [[ "$OSAC_DEPLOYMENT_NEEDED" == false ]]; then
    info "Skipping the OSAC Helm operation because the desired release is already deployed."
elif [[ -n "$EXISTING_OSAC_RELEASE" || "$OSAC_INSTALL_MODE" == upgrade ]]; then
    info "Refreshing local umbrella-chart dependencies from this checkout..."
    helm dependency build "${INSTALLER_DIR}/charts/osac"
    info "Upgrading the existing OSAC release with the custom AAP and operator images..."
    # Skip the existing config-as-code hook on upgrades: AAP rejects the
    # pre-existing cluster-fulfillment-ig Secret volume. Phase 4 syncs the
    # project and EE directly through the Controller API.
    upgrade_values_args=(--values "$UPGRADE_VALUES_FILE")
    if [[ "$VLAN_E2E_CAAS_LAB" == true ]]; then
        upgrade_values_args+=(--values "$CAAS_VALUES_FILE")
    else
        upgrade_values_args+=(--values "$OVERLAY_FILE")
    fi
    if [[ -n "$VLAN_E2E_EXTRA_VALUES_FILE" ]]; then
        upgrade_values_args+=(--values "$VLAN_E2E_EXTRA_VALUES_FILE")
    fi
    helm upgrade osac "${INSTALLER_DIR}/charts/osac" \
        --namespace "$OSAC_NAMESPACE" \
        --reset-values \
        "${upgrade_values_args[@]}" \
        --set aap.bootstrap.enabled=false \
        --set service.eventPublisher.enabled=true \
        --set aap.instanceGroups.publishTemplates.enabled=true \
        --set-string "aap.bootstrap.image=${AAP_IMAGE}" \
        --set-string "aap.configAsCode.eeImage=${AAP_IMAGE}" \
        --set-string "aap.configAsCode.projectGitUri=${AAP_PROJECT_GIT_URI}" \
        --set-string "aap.configAsCode.projectGitBranch=${AAP_PROJECT_GIT_BRANCH}" \
        --set-string "operator.image.repository=${OPERATOR_IMAGE_REPOSITORY}" \
        --set-string "operator.image.tag=${OPERATOR_IMAGE_TAG}" \
        --set-string "service.images.service.repository=${FULFILLMENT_IMAGE_REPOSITORY}" \
        --set-string "service.images.service.tag=${FULFILLMENT_IMAGE_TAG}" \
        --set-string "bmf.image.repository=${BMF_IMAGE_REPOSITORY}" \
        --set-string "bmf.image.tag=${BMF_IMAGE_TAG}" \
        --set-string "ui.auth.oidcIssuerURL=${OIDC_ISSUER_URL}" \
        --wait --timeout 40m
else
    info "Refreshing local umbrella-chart dependencies from this checkout..."
    helm dependency build "${INSTALLER_DIR}/charts/osac"
    [[ -f "$AAP_LICENSE_FILE" ]] || die "AAP license file not found: ${AAP_LICENSE_FILE}"
    info "Installing OSAC with the AgentlessNet VirtualNetwork/Subnet profile in ${OSAC_NAMESPACE}..."
    INSTALL_TARGET=install
    if [[ "$VLAN_E2E_REUSE_INFRA" == true ]]; then
        INSTALL_TARGET=install-osac
    fi
    make -C "$INSTALLER_DIR" "$INSTALL_TARGET" \
        PLATFORM=openshift \
        "DOMAIN=${CLUSTER_DOMAIN}" \
        PROFILE="$OSAC_PROFILE" \
        NS="$OSAC_NAMESPACE" \
        "AAP_LICENSE_FILE=${AAP_LICENSE_FILE}" \
        "INFRA_HELM_ARGS=${INFRA_HELM_ARGS}" \
        "EXTRA_HELM_ARGS=${EXTRA_HELM_ARGS}"
fi

CURRENT_DEPLOYMENT_SETTINGS="$(deployment_settings)" \
    || die "Could not capture the deployed AAP and networking values"
printf 'Deployment values before test: %s\n' "$PREVIOUS_DEPLOYMENT_SETTINGS"
printf 'Deployment values for test: %s\n' "$CURRENT_DEPLOYMENT_SETTINGS"

info "Waiting for the existing or newly installed OSAC/AAP deployments..."
oc wait deployment/fulfillment-grpc-server -n "$OSAC_NAMESPACE" \
    --for=condition=Available --timeout=300s >/dev/null
oc wait deployment/osac-operator -n "$OSAC_NAMESPACE" \
    --for=condition=Available --timeout=300s >/dev/null
oc wait deployment/osac-aap-controller-task -n "$OSAC_NAMESPACE" \
    --for=condition=Available --timeout=300s >/dev/null
oc wait deployment/bmf-operator-controller-manager -n "$OSAC_NAMESPACE" \
    --for=condition=Available --timeout=300s >/dev/null

AAP_BRANCH="$(helm get values osac -n "$OSAC_NAMESPACE" --all -o json | jq -er '.aap.configAsCode.projectGitBranch')" \
    || die "Could not read the current AAP project branch from Helm release values"
EXPECTED_AAP_BRANCH="${AAP_PROJECT_GIT_BRANCH:-$CURRENT_BRANCH}"
[[ "$AAP_BRANCH" == "$EXPECTED_AAP_BRANCH" ]] \
    || die "AAP project branch is ${AAP_BRANCH}; expected ${EXPECTED_AAP_BRANCH}. Update the existing AAP project before running this E2E."
info "AAP project branch: ${AAP_BRANCH}"

# Step 3: deploy or reuse the Containerlab topology.
step "STEP 3 OF 5: Deploying or reusing the Containerlab fabric"
(
    cd "$AAP_DIR"
    uv sync --locked --group development
)
resolve_mgmt_network
resolve_fabric_network
write_provider_inventory
ensure_cumulus_admin_identity
prepare_cumulus_startup_config
write_cumulus_ssh_config
ensure_containerlab_net_node
resolve_fabric_network
ensure_host_fabric_bridge
assert_containerlab_switch_images
wait_for_cumulus_guests
bmaas_configure_host_ports
bmaas_prepare_hosts
write_provider_inventory

# Step 4: prepare provider access and initialize the declared fabric trunks.
step "STEP 4 OF 5: Initializing provider and fabric"
AAP_API_CA_FILE="$TEMP_DIR/aap-api-ca.pem"
prepare_aap_ca_bundle
sync_aap_project_revision
configure_aap_execution_environment
capture_legacy_provider_state
prepare_containerlab_net_node
write_cumulus_ssh_config
prepare_containerlab_switches
configure_containerlab_fabric
assert_provider_key_survived "trunk initialization"
ensure_fabric_isolation
bmaas_register_prepared_host
prepare_containerlab_dhcp_supervisor
prepare_aap_networking_instance_group
wait_for_existing_provider_deletions \
    || die "Existing AgentlessNet resources are still deleting; provider access is preserved for recovery"
# The CLI is a local binary, not another container image.
info "Preparing a temporary CLI CA bundle and building the CLI from this checkout..."
CLI_CA_FILE="$AAP_API_CA_FILE"
(
    cd "${REPO_ROOT}/fulfillment-service"
    go build -o "$CLI_BIN" ./cmd/osac
)

OSAC_API="https://fulfillment-api-${OSAC_NAMESPACE}.${CLUSTER_DOMAIN}"
OSAC_TOKEN_SCRIPT="oc create token -n ${OSAC_NAMESPACE} ${OSAC_SERVICE_ACCOUNT} --duration=1h"
"$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" login \
    --ca-file "$CLI_CA_FILE" \
    --token-script "$OSAC_TOKEN_SCRIPT" \
    "$OSAC_API"

ensure_bootstrap_external_ip_pool
seed_quota_defaults \
    compute.vcpus \
    compute.memory_gib \
    storage.volumes \
    storage.local.gib \
    network.external_ips \
    network.nat_gateways \
    network.virtual_networks \
    images.count \
    caas.control_planes \
    "bare_metal.instances.${CAAS_WORKER_INSTANCE_TYPE}" \
    || die "Could not seed the E2E quota defaults"
ensure_osac_tenant
"$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" tenant "$OSAC_TENANT"
wait_for_tenant_default_networking
assert_fabric_isolation
if [[ "${VLAN_E2E_SUITE:-}" == caas && "$CLEANUP_MODE" != true ]]; then
    caas_assisted_service_access_preflight \
        || die "CaaS Assisted Service tenant-path preflight failed before Cluster creation"
fi
}

# Prepare an existing lab for a standalone --cleanup run. This never boots the
# cluster, deploys OSAC, or initializes the fabric.
vlan_infra_prepare_cleanup() {
    step "Standalone cleanup: removing ${VLAN_E2E_SUITE} E2E resources"
    oc get nodes >/dev/null \
        || die "The existing OpenShift cluster is unavailable; cleanup will not deploy it"
    oc wait deployment/fulfillment-grpc-server -n "$OSAC_NAMESPACE" \
        --for=condition=Available --timeout=300s >/dev/null \
        || die "The existing Fulfillment API is not available for cleanup"
    oc wait deployment/osac-operator -n "$OSAC_NAMESPACE" \
        --for=condition=Available --timeout=300s >/dev/null \
        || die "The existing OSAC operator is not available for cleanup"
    oc wait deployment/osac-aap-controller-task -n "$OSAC_NAMESPACE" \
        --for=condition=Available --timeout=300s >/dev/null \
        || die "The existing AAP controller is not available for cleanup"
    oc wait deployment/bmf-operator-controller-manager -n "$OSAC_NAMESPACE" \
        --for=condition=Available --timeout=300s >/dev/null \
        || die "The existing BMF controller is not available for cleanup"

    CLUSTER_DOMAIN="$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')"
    [[ -n "$CLUSTER_DOMAIN" ]] || die "Could not read the existing cluster domain"
    AAP_IMAGE="$(helm get values osac -n "$OSAC_NAMESPACE" --all -o json \
        | jq -er '.aap.configAsCode.eeImage')" \
        || die "Could not read the currently deployed AAP execution environment image"
    [[ "$AAP_IMAGE" =~ ^quay\.io/[A-Za-z0-9._/-]+:[A-Za-z0-9._-]+$ ]] \
        || die "The deployed AAP execution environment image reference is invalid"
    AAP_API_CA_FILE="$TEMP_DIR/aap-api-ca.pem"
    prepare_aap_ca_bundle
    sync_aap_project_revision

    resolve_mgmt_network
    if ! docker inspect "$CONTAINERLAB_NET_NODE" >/dev/null 2>&1 \
        || [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINERLAB_NET_NODE")" != true ]]; then
        die "The existing Containerlab network node is unavailable; cleanup will not deploy the fabric"
    fi
    if [[ "$SUITE_USES_EXTERNAL_ROUTING" == true ]] \
        && { ! docker inspect "$CONTAINERLAB_UPSTREAM_ROUTER" >/dev/null 2>&1 \
            || [[ "$(docker inspect -f '{{.State.Running}}' "$CONTAINERLAB_UPSTREAM_ROUTER")" != true ]]; }; then
        die "The existing upstream-router test client is unavailable; cleanup will not deploy the fabric"
    fi
    write_provider_inventory
    ensure_containerlab_switches
    ensure_cumulus_admin_identity
    write_cumulus_ssh_config
    capture_legacy_provider_state
    prepare_containerlab_net_node
    prepare_containerlab_switches
    prepare_containerlab_dhcp_supervisor
    prepare_aap_networking_instance_group
    if [[ "$SUITE_USES_NAT_GATEWAY" == true ]]; then
        configure_nat_gateway_uplink \
            || die "Could not adopt the guarded NATGateway uplink override for cleanup"
    fi

    info "Building a temporary local Fulfillment CLI for cleanup..."
    CLI_CA_FILE="$AAP_API_CA_FILE"
    (
        cd "${REPO_ROOT}/fulfillment-service"
        go build -o "$CLI_BIN" ./cmd/osac
    )
    OSAC_API="https://fulfillment-api-${OSAC_NAMESPACE}.${CLUSTER_DOMAIN}"
    OSAC_TOKEN_SCRIPT="oc create token -n ${OSAC_NAMESPACE} ${OSAC_SERVICE_ACCOUNT} --duration=1h"
    "$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" login \
        --ca-file "$CLI_CA_FILE" \
        --token-script "$OSAC_TOKEN_SCRIPT" \
        "$OSAC_API"
    "$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" \
        tenant "$OSAC_TENANT" >/dev/null \
        || die "The existing E2E tenant is unavailable; cleanup will not create it"
}

# Shared exit tail: preserve or remove run artifacts and write evidence.
vlan_infra_on_exit_tail() {
    local status="$1" cleanup_status="$2"
    local stale_dir
    if [[ -n "${CAAS_PREFLIGHT_PROBE_STATE_FILE:-}" && -f "$CAAS_PREFLIGHT_PROBE_STATE_FILE" ]]; then
        if ! caas_preflight_cleanup_probe "$CAAS_PREFLIGHT_PROBE_STATE_FILE"; then
            cleanup_status=1
            PRESERVE_E2E_RECOVERY_ARTIFACTS=true
        fi
    fi
    if ! assert_legacy_provider_state_unchanged; then
        cleanup_status=1
        PRESERVE_E2E_RECOVERY_ARTIFACTS=true
    fi
    if [[ "$status" == 0 && "$cleanup_status" != 0 ]]; then
        status=1
    fi
    if ! write_run_evidence "$status" "$cleanup_status"; then
        printf 'ERROR: could not write the requested E2E evidence to %s\n' "$VLAN_E2E_RUN_DIR" >&2
        cleanup_status=1
        status=1
    fi
    if [[ "$PRESERVE_E2E_RECOVERY_ARTIFACTS" == true ]]; then
        printf 'Recovery artifacts and provider credentials are preserved in %s\n' "$TEMP_DIR" >&2
    else
        for stale_dir in "${STALE_RECOVERY_DIRS[@]}"; do
            [[ -z "$stale_dir" || "$stale_dir" == "$TEMP_DIR" ]] || rm -rf -- "$stale_dir"
        done
        if [[ "$GENERATED_CLI_CONFIG" == true && -n "$CLI_CONFIG_DIR" ]]; then
            rm -rf -- "$CLI_CONFIG_DIR"
        fi
        if [[ "$GENERATED_CLI_BIN" == true && -n "$CLI_BIN" ]]; then
            rm -f -- "$CLI_BIN"
        fi
        [[ -z "$CLI_CA_FILE" ]] || rm -f -- "$CLI_CA_FILE"
        if [[ "$CUMULUS_SSH_CONFIG_CREATED_BY_RUN" == true ]]; then
            rm -f -- "$CUMULUS_SSH_CONFIG_FILE"
            CUMULUS_SSH_CONFIG_CREATED_BY_RUN=false
        fi
        [[ -z "$TEMP_DIR" ]] || rm -rf -- "$TEMP_DIR"
    fi
    exit "$status"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    set -euo pipefail
    umask 077
    VLAN_E2E_SUITE="${VLAN_E2E_SUITE:-full}"
    CLEANUP_MODE=false
    vlan_infra_init
    vlan_infra_up
fi
