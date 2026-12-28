import base64
import json
import os
import shlex
import sqlite3
import subprocess
import sys
from pathlib import Path

import pytest
import yaml

REPO_ROOT = Path(__file__).resolve().parents[2]
INFRA_RUNNER = REPO_ROOT / "vlan-infra.sh"
INFRA_SOURCE = INFRA_RUNNER.read_text()
AGENTLESS_RUNNER = REPO_ROOT / "vlan-e2e-agentless.sh"
AGENTLESS_SOURCE = AGENTLESS_RUNNER.read_text()
RUNNER = AGENTLESS_RUNNER
SOURCE = INFRA_SOURCE + "\n" + AGENTLESS_SOURCE
BMAAS_RUNNER = REPO_ROOT / "vlan-e2e-bmaas.sh"
BMAAS_SOURCE = BMAAS_RUNNER.read_text()


def function_block(start: str, end: str) -> str:
    for source in (INFRA_SOURCE, AGENTLESS_SOURCE):
        start_marker = f"\n{start}() {{"
        if start_marker not in source:
            continue
        start_index = source.index(start_marker) + 1
        end_marker = f"\n{end}() {{"
        if end_marker not in source[start_index:]:
            continue
        end_index = source.index(end_marker, start_index)
        return source[start_index:end_index]
    raise ValueError(f"function block {start}..{end} not found in a single runner")


def run_bash(tmp_path: Path, script: str, env: dict[str, str] | None = None):
    environment = os.environ.copy()
    environment.update(env or {})
    return subprocess.run(
        ["bash", "-c", script],
        check=False,
        capture_output=True,
        text=True,
        env=environment,
        timeout=5,
    )


def render_provider_inventory(
    tmp_path: Path, inventory_path: Path, bmaas_ports_path: Path | None = None
):
    helper = function_block("write_provider_inventory", "sync_aap_project_revision")
    heredoc_start = helper.index("<<'PY'\n") + len("<<'PY'\n")
    heredoc_end = helper.index("\nPY\n", heredoc_start)
    renderer = helper[heredoc_start:heredoc_end]
    topology_path = REPO_ROOT / "tests/e2e/agentless_net/lab/agentless-net-lab.clab.yml"
    output_path = tmp_path / "rendered-inventory.yml"
    host_path = tmp_path / "net-node-host"
    user_path = tmp_path / "net-node-user"
    manifest_path = tmp_path / "switches.json"
    environment = os.environ.copy()
    environment.update(
        MGMT_BRIDGE="virbr-agentless",
        MGMT_CIDR="192.168.162.0/24",
        MGMT_GW="192.168.162.1",
        MGMT_PREFIX="192.168.162",
        MGMT_DHCP_RANGES="192.168.162.100-192.168.162.200",
        AGENTLESS_NET_BMAAS_HOST_PORTS_FILE="" if bmaas_ports_path is None else str(bmaas_ports_path),
    )
    return subprocess.run(
        [
            sys.executable,
            "-",
            str(inventory_path),
            str(topology_path),
            str(output_path),
            str(host_path),
            str(user_path),
            str(manifest_path),
        ],
        input=renderer,
        check=False,
        capture_output=True,
        text=True,
        env=environment,
        timeout=5,
    ), output_path, manifest_path


def test_switch_ssh_quotes_remote_argv_as_shell_words(tmp_path):
    helpers = function_block("switch_ssh", "ensure_containerlab_net_node")
    capture = tmp_path / "remote-command.txt"
    marker = tmp_path / "would-execute-locally"
    payload = f"space value; touch {marker}"
    script = f"""
set -euo pipefail
CONTAINERLAB_PREFIX=clab-agentless-net-lab
CUMULUS_SSH_CONFIG_FILE=/tmp/test-ssh-config
die() {{ printf '%s\\n' "$*" >&2; exit 1; }}
ssh() {{
    [[ "$1" == -F && "$2" == "$CUMULUS_SSH_CONFIG_FILE" ]]
    [[ "$3" == osac-agentless-leaf-1-provider ]]
    printf '%s' "$4" >"$CAPTURE"
}}
{helpers}
switch_exec clab-agentless-net-lab-leaf-1 printf '%s' "$REMOTE_PAYLOAD"
"""
    result = run_bash(
        tmp_path,
        script,
        {"CAPTURE": str(capture), "REMOTE_PAYLOAD": payload},
    )

    assert result.returncode == 0, result.stderr
    assert shlex.split(capture.read_text()) == ["sudo", "-n", "printf", "%s", payload]
    assert not marker.exists()


def test_switch_ssh_does_not_consume_remaining_switch_loop_input(tmp_path):
    helpers = function_block("switch_ssh", "ensure_containerlab_net_node")
    capture = tmp_path / "ssh-aliases.txt"
    script = f"""
set -euo pipefail
CONTAINERLAB_PREFIX=clab-agentless-net-lab
CUMULUS_SSH_CONFIG_FILE=/tmp/test-ssh-config
CAPTURE={shlex.quote(str(capture))}
ssh() {{
    cat >/dev/null
    printf '%s\\n' "$3" >>"$CAPTURE"
}}
{helpers}
while IFS= read -r switch; do
    switch_admin_user_exec "$switch" true
done < <(printf '%s\\n' \\
    clab-agentless-net-lab-leaf-1 clab-agentless-net-lab-leaf-2)
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert capture.read_text().splitlines() == [
        "osac-agentless-leaf-1-admin",
        "osac-agentless-leaf-2-admin",
    ]


def test_cumulus_ssh_config_refreshes_stale_config_with_named_lab_aliases(tmp_path):
    helper = function_block("write_cumulus_ssh_config", "switch_ssh")
    manifest = tmp_path / "switches.json"
    manifest.write_text(
        json.dumps(
            {
                "switches": [
                    {
                        "name": "clab-agentless-net-lab-leaf-1",
                        "ansible_host": "192.168.162.11",
                        "ansible_user": "cumulus",
                        "ansible_port": 22,
                    },
                    {
                        "name": "clab-agentless-net-lab-leaf-2",
                        "ansible_host": "192.168.162.12",
                        "ansible_user": "cumulus",
                        "ansible_port": 22,
                    },
                ]
            }
        )
    )
    config = tmp_path / "ssh_config"
    config.write_text("stale SSH config from an earlier lab run\n")
    script = f"""
set -euo pipefail
SWITCH_MANIFEST_FILE={shlex.quote(str(manifest))}
CONTAINERLAB_PREFIX=clab-agentless-net-lab
CUMULUS_LAB_ADMIN_KEY=/keys/admin_ed25519
SSH_PRIVATE_KEY_FILE=/tmp/provider_ed25519
TEMP_DIR=/tmp/osac-run
CUMULUS_SSH_CONFIG_FILE={shlex.quote(str(config))}
{helper}
write_cumulus_ssh_config
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    content = config.read_text()
    assert "Host osac-agentless-leaf-1-admin" in content
    assert "Host osac-agentless-leaf-2-provider" in content
    assert "HostName 192.168.162.11" in content
    assert "IdentityFile \"/keys/admin_ed25519\"" in content
    assert "IdentityFile \"/tmp/provider_ed25519\"" in content
    assert "stale SSH config" not in content
    assert 'UserKnownHostsFile "/tmp/osac-run/known_hosts"' in content
    assert "StrictHostKeyChecking accept-new" in content
    assert config.stat().st_mode & 0o777 == 0o600


def test_startup_config_embeds_only_the_admin_public_key(tmp_path):
    helper = function_block("prepare_cumulus_startup_config", "write_cumulus_ssh_config")
    public_key = "ssh-ed25519 AAAAC3Nza-admin osac-agentless-lab-admin"
    public_key_file = tmp_path / "admin.pub"
    public_key_file.write_text(public_key + "\n")
    startup_config = tmp_path / "cumulus-startup.cfg"
    script = f"""
set -euo pipefail
TEMP_DIR={shlex.quote(str(tmp_path))}
CUMULUS_ADMIN_PUBLIC_KEY_FILE={shlex.quote(str(public_key_file))}
CUMULUS_STARTUP_CONFIG=
{helper}
prepare_cumulus_startup_config
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert startup_config.read_text().count(public_key) == 2
    assert "install -d -m 0700 /home/cumulus/.ssh" in startup_config.read_text()
    assert startup_config.stat().st_mode & 0o777 == 0o600


def test_old_container_image_is_refused_for_boxen_lab(tmp_path):
    helpers = function_block("assert_containerlab_switch_images", "wait_for_cumulus_guests")
    script = f"""
set -euo pipefail
SWITCH_MANIFEST_FILE=/tmp/ignored-switches.json
CUMULUS_VX_IMAGE=boxen-nvidia_cumulusvx:5.16.5
CUMULUS_IMAGE_ID=sha256:expected
ensure_containerlab_switches() {{ :; }}
jq() {{ printf '%s\\n' clab-agentless-net-lab-leaf-1; }}
docker() {{
    case "$3" in
        *Config.Image*) printf '%s' networkop/cx:5.3.0 ;;
        *.Image*) printf '%s' sha256:old ;;
        *) return 2 ;;
    esac
}}
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
{helpers}
assert_containerlab_switch_images
"""
    result = run_bash(tmp_path, script)

    assert result.returncode != 0
    assert "expected boxen-nvidia_cumulusvx:5.16.5" in result.stderr


def test_guest_readiness_timeout_is_bounded(tmp_path):
    helpers = function_block("wait_for_cumulus_guests", "prepare_containerlab_switches")
    script = f"""
set -euo pipefail
SECONDS=0
CONTAINERLAB_PREFIX=clab-agentless-net-lab
SWITCH_MANIFEST_FILE=/tmp/ignored-switches.json
CUMULUS_VERSION=5.16.5
ensure_containerlab_switches() {{ :; }}
jq() {{ printf '%s\\n' clab-agentless-net-lab-leaf-1; }}
docker() {{
    case "$1" in
        inspect) printf '%s\\n' starting ;;
        logs) return 0 ;;
        *) return 2 ;;
    esac
}}
switch_admin_user_exec() {{ return 1; }}
sleep() {{ SECONDS=$((SECONDS + 1200)); }}
info() {{ :; }}
{helpers}
wait_for_cumulus_guests
"""
    result = run_bash(tmp_path, script)

    assert result.returncode != 0
    assert "did not become healthy and SSH-ready within 20 minutes" in result.stderr


def test_owned_aap_ssh_key_from_interrupted_run_is_adopted_for_cleanup(tmp_path):
    helper = function_block("ensure_aap_ssh_key", "ensure_cumulus_admin_identity")
    private_key = "temporary key bytes from an interrupted run"
    key_base64 = base64.b64encode(private_key.encode()).decode()
    secret_json = json.dumps(
        {
            "metadata": {"annotations": {"osac.openshift.io/agentless-vn-ssh": "OSAC-5529"}},
            "data": {"AGENTLESS_NET_SSH_PRIVATE_KEY": key_base64},
        }
    )
    script = f"""
set -euo pipefail
TEMP_DIR={shlex.quote(str(tmp_path))}
AAP_NETWORKING_SECRET=network-fulfillment-ig
OSAC_NAMESPACE=agentless-lab
AAP_SSH_KEY_SECRET_KEY=AGENTLESS_NET_SSH_PRIVATE_KEY
AAP_SSH_KEY_SECRET_ANNOTATION=osac.openshift.io/agentless-vn-ssh
SSH_KEY_CREATED_BY_RUN=false
SSH_KEY_EXPECTED_BASE64=
SSH_KEY_ORIGINAL_ANNOTATION=
SECRET_JSON={shlex.quote(secret_json)}
oc() {{ printf '%s' "$SECRET_JSON"; }}
ssh-keygen() {{ printf 'ssh-ed25519 test-key osac-test\\n'; }}
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
{helper}
ensure_aap_ssh_key
[[ "$SSH_KEY_CREATED_BY_RUN" == true ]]
[[ "$SSH_KEY_EXPECTED_BASE64" == {shlex.quote(key_base64)} ]]
[[ -z "$SSH_KEY_ORIGINAL_ANNOTATION" ]]
[[ "$SSH_PRIVATE_KEY_FILE" == "$TEMP_DIR/agentless-net-id_ed25519" ]]
"""

    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr


def test_nvue_interface_config_reads_set_object_after_header(tmp_path):
    helper = function_block("nvue_interface_config", "create_dhcp_client_container")
    nvue_output = json.dumps(
        [
            {"header": {"model": "Cumulus Linux"}},
            {
                "set": {
                    "interface": {
                        "swp2": {"bridge": {"domain": {"br_default": {"access": 2}}}},
                        "swp3": {"bridge": {"domain": {"br_default": {"access": 3}}}},
                    }
                }
            },
        ]
    )
    swp2 = json.dumps({"bridge": {"domain": {"br_default": {"access": 2}}}}, separators=(",", ":"))
    swp3 = json.dumps({"bridge": {"domain": {"br_default": {"access": 3}}}}, separators=(",", ":"))
    script = f"""
set -euo pipefail
NVUE_OUTPUT={shlex.quote(nvue_output)}
switch_exec() {{ printf '%s' "$NVUE_OUTPUT"; }}
{helper}
[[ "$(nvue_interface_config leaf-2 swp2)" == {shlex.quote(swp2)} ]]
[[ "$(nvue_interface_config leaf-2 swp3)" == {shlex.quote(swp3)} ]]
NVUE_OUTPUT='[{{"header":{{"model":"Cumulus Linux"}}}},{{"set":{{"interface":{{}}}}}}]'
[[ "$(nvue_interface_config leaf-2 swp2)" == null ]]
NVUE_OUTPUT={shlex.quote(json.dumps({"set": {"interface": {"swp2": {"bridge": {"domain": {"br_default": {"access": 2}}}}}}}))}
[[ "$(nvue_interface_config leaf-2 swp2)" == {shlex.quote(swp2)} ]]
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr


def test_nvue_diff_reader_accepts_exit_one_when_commands_are_returned(tmp_path):
    helper = function_block("switch_nvue_diff", "ensure_containerlab_net_node")
    script = f"""
set -euo pipefail
ADMIN_DIFF='nv unset system aaa user cumulus ssh authorized-key osac_e2e_test'
ADMIN_STATUS=1
PROVIDER_DIFF='nv set interface swp1 bridge domain br_default'
PROVIDER_STATUS=1
switch_admin_user_exec() {{ printf '%s' "$ADMIN_DIFF"; return "$ADMIN_STATUS"; }}
switch_exec() {{ printf '%s' "$PROVIDER_DIFF"; return "$PROVIDER_STATUS"; }}
{helper}
[[ "$(switch_nvue_diff admin leaf-1)" == "$ADMIN_DIFF" ]]
[[ "$(switch_nvue_diff provider leaf-2)" == "$PROVIDER_DIFF" ]]
ADMIN_DIFF=
ADMIN_STATUS=0
[[ -z "$(switch_nvue_diff admin leaf-1)" ]]
ADMIN_STATUS=1
if switch_nvue_diff admin leaf-1; then exit 1; fi
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr


def test_external_ip_pool_list_normalizes_omitted_empty_items(tmp_path):
    helper = function_block("external_ip_pool_list_items", "external_ip_pool_rpc_error_is_not_found")
    response_file = tmp_path / "pool-list.json"
    script = f"""
set -euo pipefail
RESPONSE={shlex.quote(str(response_file))}
{helper}
printf '%s' '{{}}' >"$RESPONSE"
[[ "$(external_ip_pool_list_items "$RESPONSE")" == '[]' ]]
printf '%s' '{{"items":[]}}' >"$RESPONSE"
[[ "$(external_ip_pool_list_items "$RESPONSE")" == '[]' ]]
printf '%s' '{{"items":[{{"id":"pool-id"}}]}}' >"$RESPONSE"
[[ "$(external_ip_pool_list_items "$RESPONSE")" == '[{{"id":"pool-id"}}]' ]]
printf '%s' '{{"items":{{}}}}' >"$RESPONSE"
if external_ip_pool_list_items "$RESPONSE" >/dev/null 2>&1; then exit 1; fi
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr


def test_external_ip_result_matches_the_typed_address_artifact(tmp_path: Path) -> None:
    helper = function_block("external_ip_assert_result", "external_ip_assert_state")
    valid = json.dumps({"osac_result": {"external_ip": {"address": "198.18.1.10"}}})
    invalid = json.dumps({"osac_result": {"external_ip": {"address": "198.18.1.11"}}})
    script = f"""
set -euo pipefail
{helper}
external_ip_assert_result {shlex.quote(valid)} 198.18.1.10
if external_ip_assert_result {shlex.quote(invalid)} 198.18.1.10; then exit 1; fi
if external_ip_assert_result '{{}}' 198.18.1.10; then exit 1; fi
"""

    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr


def test_external_ip_replay_checks_saved_api_id_and_typed_address(tmp_path: Path) -> None:
    helper = function_block("external_ip_assert_result", "external_ip_assert_state")
    task_input = json.dumps({"resource": {"id": "external-ip-api-id"}})
    result_file = tmp_path / "replay-result.json"
    result_file.write_text(
        json.dumps(
            {
                "artifacts": {
                    "osac_result": {"external_ip": {"address": "198.18.1.10"}}
                }
            }
        )
    )
    script = f"""
set -euo pipefail
TASK_INPUT={shlex.quote(task_input)}
RESULT_FILE={shlex.quote(str(result_file))}
{helper}
external_ip_assert_replay_result "$TASK_INPUT" "$RESULT_FILE" external-ip-api-id 198.18.1.10
if external_ip_assert_replay_result "$TASK_INPUT" "$RESULT_FILE" other-id 198.18.1.10; then exit 1; fi
if external_ip_assert_replay_result "$TASK_INPUT" "$RESULT_FILE" external-ip-api-id 198.18.1.11; then exit 1; fi
"""

    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr


def test_external_ip_pool_cidr_can_be_overridden_for_a_lab_run(tmp_path):
    assignment = next(
        line for line in SOURCE.splitlines() if line.startswith("EXTERNAL_IP_POOL_CIDR=")
    )
    script = f"""
set -euo pipefail
{assignment}
printf '%s' "$EXTERNAL_IP_POOL_CIDR"
"""
    result = run_bash(tmp_path, script, {"EXTERNAL_IP_POOL_CIDR": "203.0.113.0/24"})

    assert result.returncode == 0, result.stderr
    assert result.stdout == "203.0.113.0/24"


def test_external_ip_pool_default_selects_a_non_overlapping_test_cidr(tmp_path):
    helpers = (
        function_block("external_ip_pool_list_items", "external_ip_pool_rpc_error_is_not_found")
        + "\n"
        + function_block("resolve_external_ip_pool_cidr", "external_ip_pool_rpc_error_is_not_found")
    )
    request_file = tmp_path / "shared-pool-list.request.json"
    script = f"""
set -euo pipefail
TEMP_DIR={shlex.quote(str(tmp_path))}
EXTERNAL_IP_POOL_CIDR_EXPLICIT=false
EXTERNAL_IP_POOL_CIDR=198.51.100.0/24
EXTERNAL_IP_POOL_CIDR_RESOLVED=false
REQUEST_CAPTURE={shlex.quote(str(request_file))}
info() {{ :; }}
external_ip_pool_rpc() {{
    [[ "$1" == List ]]
    cp "$2" "$REQUEST_CAPTURE"
    printf '%s' '{{"items":[{{"metadata":{{"name":"leftover-e2e-pool","tenant":"shared"}},"spec":{{"cidrs":["198.51.100.0/24"]}}}}]}}' >"$3"
}}
{helpers}
resolve_external_ip_pool_cidr
[[ "$EXTERNAL_IP_POOL_CIDR" == 198.18.0.0/24 ]]
[[ "$EXTERNAL_IP_POOL_CIDR_RESOLVED" == true ]]
jq -e '.filter == "this.metadata.tenant == \\"shared\\""' "$REQUEST_CAPTURE" >/dev/null
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr


def test_external_ip_pool_explicit_cidr_reports_overlap_before_create(tmp_path):
    helpers = (
        function_block("external_ip_pool_list_items", "external_ip_pool_rpc_error_is_not_found")
        + "\n"
        + function_block("resolve_external_ip_pool_cidr", "external_ip_pool_rpc_error_is_not_found")
    )
    script = f"""
set -euo pipefail
TEMP_DIR={shlex.quote(str(tmp_path))}
EXTERNAL_IP_POOL_CIDR_EXPLICIT=true
EXTERNAL_IP_POOL_CIDR=198.51.100.0/24
EXTERNAL_IP_POOL_CIDR_RESOLVED=false
info() {{ :; }}
external_ip_pool_rpc() {{
    printf '%s' '{{"items":[{{"metadata":{{"name":"leftover-e2e-pool","tenant":"shared"}},"spec":{{"cidrs":["198.51.100.0/24"]}}}}]}}' >"$3"
}}
{helpers}
if resolve_external_ip_pool_cidr; then exit 1; fi
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert "overlaps existing shared pool leftover-e2e-pool" in result.stderr


def test_provider_key_checkpoint_detects_nvues_key_disappearance(tmp_path):
    helper = function_block("assert_provider_key_survived", "ensure_containerlab_net_node")
    manifest = tmp_path / "switches.json"
    manifest.write_text(
        json.dumps(
            {
                "switches": [
                    {"name": "clab-agentless-net-lab-leaf-1"},
                    {"name": "clab-agentless-net-lab-leaf-2"},
                ]
            }
        )
    )
    script = f"""
set -euo pipefail
PROVIDER_NVUE_KEY_ID=osac_e2e_test
SWITCH_MANIFEST_FILE={shlex.quote(str(manifest))}
KEY_STATE=absent
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ :; }}
switch_admin_user_exec() {{
    local switch="$1"
    if [[ "$switch" == clab-agentless-net-lab-leaf-2 && "$KEY_STATE" == absent ]]; then
        printf '%s' '{{"osac-agentless-lab-admin":{{"type":"ssh-ed25519","key":"redacted"}}}}'
    else
        printf '%s' '{{"osac_e2e_test":{{"type":"ssh-ed25519","key":"redacted"}}}}'
    fi
}}
switch_provider_user_exec() {{
    [[ "$2" == sudo && "$3" == -n && "$4" == true ]]
    [[ "$1" != clab-agentless-net-lab-leaf-2 || "$KEY_STATE" != absent ]]
}}
{helper}
assert_provider_key_survived 'AAP rehydration'
"""
    result = run_bash(tmp_path, script)

    assert result.returncode != 0
    assert "disappeared after AAP rehydration on clab-agentless-net-lab-leaf-2" in result.stderr


def test_provider_key_checkpoint_can_focus_on_the_a2_switch(tmp_path):
    helper = function_block("assert_provider_key_survived", "ensure_containerlab_net_node")
    manifest = tmp_path / "switches.json"
    manifest.write_text(
        json.dumps(
            {
                "switches": [
                    {"name": "clab-agentless-net-lab-leaf-1"},
                    {"name": "clab-agentless-net-lab-leaf-2"},
                ]
            }
        )
    )
    capture = tmp_path / "checkpoint.log"
    script = f"""
set -euo pipefail
PROVIDER_NVUE_KEY_ID=osac_e2e_test
SWITCH_MANIFEST_FILE={shlex.quote(str(manifest))}
CAPTURE={shlex.quote(str(capture))}
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ printf 'INFO: %s\\n' "$*" >>"$CAPTURE"; }}
switch_admin_user_exec() {{
    printf 'admin:%s\\n' "$1" >>"$CAPTURE"
    printf '%s' '{{"osac_e2e_test":{{"type":"ssh-ed25519","key":"redacted"}}}}'
}}
switch_provider_user_exec() {{
    printf 'provider:%s\\n' "$1" >>"$CAPTURE"
}}
{helper}
assert_provider_key_survived 'before A2 provider preflight' clab-agentless-net-lab-leaf-2
grep -Fxq 'admin:clab-agentless-net-lab-leaf-2' "$CAPTURE"
grep -Fxq 'provider:clab-agentless-net-lab-leaf-2' "$CAPTURE"
if grep -Fxq 'admin:clab-agentless-net-lab-leaf-1' "$CAPTURE"; then exit 1; fi
if grep -Fxq 'provider:clab-agentless-net-lab-leaf-1' "$CAPTURE"; then exit 1; fi
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr


def test_provider_key_is_installed_through_nvue(tmp_path):
    helper = (
        function_block("switch_nvue_diff", "ensure_containerlab_net_node")
        + "\n"
        + function_block("install_containerlab_switch_provider_key", "prepare_containerlab_switches")
    )
    capture = tmp_path / "nvue-commands.txt"
    script = f"""
set -euo pipefail
PROVIDER_NVUE_KEY_ID=osac_e2e_test
declare -A SWITCH_NVUE_KEY_INSTALLED_BY_RUN=()
APPLIED=false
CAPTURE={shlex.quote(str(capture))}
LOG_CAPTURE={shlex.quote(str(tmp_path / "install.log"))}
info() {{ printf 'INFO: %s\\n' "$*" >>"$LOG_CAPTURE"; }}
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
switch_admin_user_exec() {{
    local switch="$1"
    shift
    [[ "$switch" == clab-agentless-net-lab-leaf-2 ]]
    printf '%s\\n' "$*" >>"$CAPTURE"
    case "$*" in
        'nv config diff --output commands') ;;
        'nv show system aaa user cumulus ssh authorized-key --output json')
            if [[ "$APPLIED" == true ]]; then
                printf '%s' '{{"osac-agentless-lab-admin":{{"type":"ssh-ed25519","key":"adminblob"}},"osac_e2e_test":{{"type":"ssh-ed25519","key":"providerblob"}}}}'
            else
                printf '%s' '{{"osac-agentless-lab-admin":{{"type":"ssh-ed25519","key":"adminblob"}}}}'
            fi
            ;;
        'nv set system aaa user cumulus ssh authorized-key osac_e2e_test key providerblob') ;;
        'nv set system aaa user cumulus ssh authorized-key osac_e2e_test type ssh-ed25519') ;;
        'nv config apply --assume-yes') APPLIED=true ;;
        *) return 2 ;;
    esac
}}
{helper}
install_containerlab_switch_provider_key clab-agentless-net-lab-leaf-2 ssh-ed25519 providerblob
[[ "${{SWITCH_NVUE_KEY_INSTALLED_BY_RUN[clab-agentless-net-lab-leaf-2]}}" == true ]]
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert capture.read_text().splitlines() == [
        "nv config diff --output commands",
        "nv show system aaa user cumulus ssh authorized-key --output json",
        "nv set system aaa user cumulus ssh authorized-key osac_e2e_test key providerblob",
        "nv set system aaa user cumulus ssh authorized-key osac_e2e_test type ssh-ed25519",
        "nv config apply --assume-yes",
        "nv show system aaa user cumulus ssh authorized-key --output json",
    ]
    assert (tmp_path / "install.log").read_text().splitlines() == [
        "INFO: Installing per-run provider NVUE key on clab-agentless-net-lab-leaf-2.",
        "INFO: Per-run provider NVUE key installation verified on clab-agentless-net-lab-leaf-2.",
    ]


def test_persistent_admin_key_is_registered_before_nvue_apply(tmp_path):
    helper = (
        function_block("switch_nvue_diff", "ensure_containerlab_net_node")
        + "\n"
        + function_block("ensure_containerlab_admin_nvue_key", "install_containerlab_switch_provider_key")
    )
    public_key = tmp_path / "admin.pub"
    public_key.write_text("ssh-ed25519 adminblob osac-admin\n")
    capture = tmp_path / "nvue-admin-commands.txt"
    script = f"""
set -euo pipefail
CUMULUS_ADMIN_NVUE_KEY_ID=osac-agentless-e2e-admin
CUMULUS_ADMIN_PUBLIC_KEY_FILE={shlex.quote(str(public_key))}
APPLIED=false
CAPTURE={shlex.quote(str(capture))}
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
switch_admin_user_exec() {{
    local switch="$1"
    shift
    [[ "$switch" == clab-agentless-net-lab-leaf-1 ]]
    printf '%s\\n' "$*" >>"$CAPTURE"
    case "$*" in
        'nv config diff --output commands') ;;
        'nv show system aaa user cumulus ssh authorized-key --output json')
            if [[ "$APPLIED" == true ]]; then
                printf '%s' '{{"stale-admin":{{"type":"ssh-ed25519","key":"oldblob"}},"osac-agentless-e2e-admin":{{"type":"ssh-ed25519","key":"adminblob"}}}}'
            else
                printf '%s' '{{"stale-admin":{{"type":"ssh-ed25519","key":"oldblob"}}}}'
            fi
            ;;
        'nv set system aaa user cumulus ssh authorized-key osac-agentless-e2e-admin key adminblob') ;;
        'nv set system aaa user cumulus ssh authorized-key osac-agentless-e2e-admin type ssh-ed25519') ;;
        'nv config apply --assume-yes') APPLIED=true ;;
        'true') ;;
        *) return 2 ;;
    esac
}}
{helper}
ensure_containerlab_admin_nvue_key clab-agentless-net-lab-leaf-1
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert capture.read_text().splitlines() == [
        "nv config diff --output commands",
        "nv show system aaa user cumulus ssh authorized-key --output json",
        "nv set system aaa user cumulus ssh authorized-key osac-agentless-e2e-admin key adminblob",
        "nv set system aaa user cumulus ssh authorized-key osac-agentless-e2e-admin type ssh-ed25519",
        "nv config apply --assume-yes",
        "nv show system aaa user cumulus ssh authorized-key --output json",
        "true",
    ]


def test_stale_provider_keys_are_reclaimed_before_key_installation(tmp_path):
    helper = (
        function_block("switch_nvue_diff", "assert_provider_key_survived")
        + "\n"
        + function_block("discard_containerlab_stale_candidate", "reclaim_containerlab_provider_keys")
        + "\n"
        + function_block("reclaim_containerlab_provider_keys", "install_containerlab_switch_provider_key")
    )
    state = tmp_path / "state"
    state.mkdir()
    keys = state / "keys"
    keys.write_text(
        "osac-agentless-e2e-admin\n"
        "osac_e2e_1793803069_1899008\n"
        "osac_e2e_1793807380_2191235\n"
        "osac_e2e_1793809370_2244559\n"
    )
    (state / "pending").write_text(
        "nv set system aaa user cumulus ssh authorized-key osac_e2e_cleanup_1794480521 key '*'\n"
        "nv set system aaa user cumulus ssh authorized-key osac_e2e_cleanup_1794480521 type ssh-ed25519\n"
        "nv unset system aaa user cumulus ssh authorized-key osac_e2e_1793807380_2191235\n"
    )
    capture = tmp_path / "nvue-reclaim-commands.txt"
    script = f"""
set -euo pipefail
PROVIDER_NVUE_KEY_ID=osac_e2e_test
STATE={shlex.quote(str(state))}
CAPTURE={shlex.quote(str(capture))}
LOG_CAPTURE={shlex.quote(str(tmp_path / "reclaim.log"))}
info() {{ printf 'INFO: %s\\n' "$*" >>"$LOG_CAPTURE"; }}
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
apply_pending() {{
    [[ -f "$STATE/pending" ]] || return 0
    while read -r _ _ _ _ _ _ _ _ staged_key; do
        [[ -n "$staged_key" ]] || continue
        grep -Fxv "$staged_key" "$STATE/keys" >"$STATE/keys.new" || true
        mv "$STATE/keys.new" "$STATE/keys"
    done <"$STATE/pending"
    rm -f "$STATE/pending"
}}
switch_admin_user_exec() {{
    local switch="$1"
    shift
    [[ "$switch" == clab-agentless-net-lab-leaf-1 ]]
    printf '%s\\n' "$*" >>"$CAPTURE"
    case "$*" in
        'nv config diff --output commands')
            if [[ -f "$STATE/pending" ]]; then cat "$STATE/pending"; fi
            ;;
        'nv config detach') rm -f "$STATE/pending" ;;
        'nv config apply --assume-yes') apply_pending ;;
        'nv show system aaa user cumulus ssh authorized-key --output json')
            jq -R -s 'split("\\n") | map(select(length > 0)) | map({{(.): {{type: "ssh-ed25519", key: "redacted"}}}}) | add // {{}}' "$STATE/keys"
            ;;
        'nv unset system aaa user cumulus ssh authorized-key '*)
            printf '%s\\n' "$*" >>"$STATE/pending"
            ;;
        *) return 2 ;;
    esac
}}
{helper}
reclaim_containerlab_provider_keys clab-agentless-net-lab-leaf-1
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert keys.read_text().splitlines() == ["osac-agentless-e2e-admin"]
    assert not (state / "pending").exists()
    assert capture.read_text().splitlines() == [
        "nv config diff --output commands",
        "nv config detach",
        "nv config diff --output commands",
        "nv show system aaa user cumulus ssh authorized-key --output json",
        "nv unset system aaa user cumulus ssh authorized-key osac_e2e_1793803069_1899008",
        "nv unset system aaa user cumulus ssh authorized-key osac_e2e_1793807380_2191235",
        "nv unset system aaa user cumulus ssh authorized-key osac_e2e_1793809370_2244559",
        "nv config apply --assume-yes",
        "nv config diff --output commands",
        "nv config diff --output commands",
        "nv show system aaa user cumulus ssh authorized-key --output json",
    ]
    assert (tmp_path / "reclaim.log").read_text().splitlines() == [
        "INFO: Discarded stale per-run NVUE provider-key candidates on clab-agentless-net-lab-leaf-1.",
        "INFO: Reclaimed stale per-run NVUE provider keys on clab-agentless-net-lab-leaf-1.",
    ]


def test_stale_provider_key_candidate_is_discarded_not_applied(tmp_path):
    helper = (
        function_block("switch_nvue_diff", "assert_provider_key_survived")
        + "\n"
        + function_block("discard_containerlab_stale_candidate", "reclaim_containerlab_provider_keys")
        + "\n"
        + function_block("reclaim_containerlab_provider_keys", "install_containerlab_switch_provider_key")
    )
    state = tmp_path / "state"
    state.mkdir()
    (state / "keys").write_text("osac-agentless-e2e-admin\n")
    (state / "pending").write_text(
        "nv unset system aaa user cumulus ssh authorized-key osac_e2e_1793809843_2294040\n"
        "nv set system aaa user cumulus ssh authorized-key osac_e2e_1792485956_1564777 key '*'\n"
        "nv set system aaa user cumulus ssh authorized-key osac_e2e_1792485956_1564777 type ssh-ed25519\n"
    )
    capture = tmp_path / "nvue-reclaim-commands.txt"
    script = f"""
set -euo pipefail
PROVIDER_NVUE_KEY_ID=osac_e2e_test
STATE={shlex.quote(str(state))}
CAPTURE={shlex.quote(str(capture))}
LOG_CAPTURE={shlex.quote(str(tmp_path / "reclaim.log"))}
info() {{ printf 'INFO: %s\\n' "$*" >>"$LOG_CAPTURE"; }}
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
switch_admin_user_exec() {{
    local switch="$1"
    shift
    [[ "$switch" == clab-agentless-net-lab-leaf-2 ]]
    printf '%s\\n' "$*" >>"$CAPTURE"
    case "$*" in
        'nv config diff --output commands')
            if [[ -f "$STATE/pending" ]]; then cat "$STATE/pending"; fi
            ;;
        'nv config detach') rm -f "$STATE/pending" ;;
        'nv show system aaa user cumulus ssh authorized-key --output json')
            jq -R -s 'split("\\n") | map(select(length > 0)) | map({{(.): {{type: "ssh-ed25519", key: "redacted"}}}}) | add // {{}}' "$STATE/keys"
            ;;
        'nv config apply --assume-yes') return 2 ;;
        *) return 2 ;;
    esac
}}
{helper}
reclaim_containerlab_provider_keys clab-agentless-net-lab-leaf-2
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert not (state / "pending").exists()
    assert capture.read_text().splitlines() == [
        "nv config diff --output commands",
        "nv config detach",
        "nv config diff --output commands",
        "nv show system aaa user cumulus ssh authorized-key --output json",
    ]
    assert (tmp_path / "reclaim.log").read_text().splitlines() == [
        "INFO: Discarded stale per-run NVUE provider-key candidates on clab-agentless-net-lab-leaf-2.",
    ]


def test_stacked_stale_candidates_are_discarded_until_empty(tmp_path):
    helper = (
        function_block("switch_nvue_diff", "assert_provider_key_survived")
        + "\n"
        + function_block("discard_containerlab_stale_candidate", "reclaim_containerlab_provider_keys")
    )
    state = tmp_path / "state"
    state.mkdir()
    (state / "layer-2").write_text(
        "nv unset system aaa user cumulus ssh authorized-key osac_e2e_1793810331_2352989\n"
        "nv set system aaa user cumulus ssh authorized-key osac_e2e_1793809843_2294040 key '*'\n"
    )
    (state / "layer-1").write_text(
        "nv unset system aaa user cumulus ssh authorized-key osac_e2e_1793811963_2530731\n"
        "nv set system aaa user cumulus ssh authorized-key osac_e2e_1793810331_2352989 key '*'\n"
        "nv set system aaa user cumulus ssh authorized-key osac_e2e_1793810331_2352989 type ssh-ed25519\n"
    )
    (state / "top").write_text("layer-1\n")
    capture = tmp_path / "nvue-discard-commands.txt"
    script = f"""
set -euo pipefail
STATE={shlex.quote(str(state))}
CAPTURE={shlex.quote(str(capture))}
LOG_CAPTURE={shlex.quote(str(tmp_path / "discard.log"))}
info() {{ printf 'INFO: %s\\n' "$*" >>"$LOG_CAPTURE"; }}
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
switch_admin_user_exec() {{
    local switch="$1"
    shift
    [[ "$switch" == clab-agentless-net-lab-leaf-1 ]]
    printf '%s\\n' "$*" >>"$CAPTURE"
    case "$*" in
        'nv config diff --output commands')
            top="$(cat "$STATE/top" 2>/dev/null || true)"
            if [[ -n "$top" ]]; then cat "$STATE/$top"; fi
            ;;
        'nv config detach')
            top="$(cat "$STATE/top" 2>/dev/null || true)"
            case "$top" in
                layer-1) printf 'layer-2\\n' >"$STATE/top" ;;
                layer-2) rm -f "$STATE/top" ;;
                *) return 2 ;;
            esac
            ;;
        *) return 2 ;;
    esac
}}
{helper}
discard_containerlab_stale_candidate clab-agentless-net-lab-leaf-1
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert not (state / "top").exists()
    assert capture.read_text().splitlines() == [
        "nv config diff --output commands",
        "nv config detach",
        "nv config diff --output commands",
        "nv config detach",
        "nv config diff --output commands",
    ]
    assert (tmp_path / "discard.log").read_text().splitlines() == [
        "INFO: Discarded stale per-run NVUE provider-key candidates on clab-agentless-net-lab-leaf-1.",
    ]


def test_provider_identity_stale_candidate_is_discarded_as_root(tmp_path):
    helper = (
        function_block("switch_nvue_diff", "assert_provider_key_survived")
        + "\n"
        + function_block("discard_containerlab_stale_candidate", "reclaim_containerlab_provider_keys")
    )
    state = tmp_path / "state"
    state.mkdir()
    (state / "pending").write_text(
        "nv unset system aaa user cumulus ssh authorized-key osac_e2e_1793812660_2613085\n"
        "nv set system aaa user cumulus ssh authorized-key osac_e2e_1793810331_2352989 key '*'\n"
    )
    capture = tmp_path / "nvue-provider-discard.txt"
    script = f"""
set -euo pipefail
STATE={shlex.quote(str(state))}
CAPTURE={shlex.quote(str(capture))}
info() {{ :; }}
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
switch_admin_user_exec() {{
    printf 'admin:%s\\n' "$*" >>"$CAPTURE"
    return 3
}}
switch_exec() {{
    local switch="$1"
    shift
    [[ "$switch" == clab-agentless-net-lab-leaf-2 ]]
    printf 'provider:%s\\n' "$*" >>"$CAPTURE"
    case "$*" in
        'nv config diff --output commands')
            if [[ -f "$STATE/pending" ]]; then cat "$STATE/pending"; fi
            ;;
        'nv config detach') rm -f "$STATE/pending" ;;
        *) return 2 ;;
    esac
}}
{helper}
discard_containerlab_stale_candidate clab-agentless-net-lab-leaf-2 provider
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert not (state / "pending").exists()
    assert capture.read_text().splitlines() == [
        "provider:nv config diff --output commands",
        "provider:nv config detach",
        "provider:nv config diff --output commands",
    ]


def test_post_install_stale_candidate_is_discarded(tmp_path):
    helper = (
        function_block("switch_nvue_diff", "assert_provider_key_survived")
        + "\n"
        + function_block("discard_containerlab_stale_candidate", "reclaim_containerlab_provider_keys")
    )
    state = tmp_path / "state"
    state.mkdir()
    (state / "pending").write_text(
        "nv unset system aaa user cumulus ssh authorized-key osac_e2e_1793811276_2457697\n"
        "nv set system aaa user cumulus ssh authorized-key osac_e2e_1793810331_2352989 key '*'\n"
        "nv set system aaa user cumulus ssh authorized-key osac_e2e_1793810331_2352989 type ssh-ed25519\n"
    )
    capture = tmp_path / "nvue-discard-commands.txt"
    script = f"""
set -euo pipefail
STATE={shlex.quote(str(state))}
CAPTURE={shlex.quote(str(capture))}
info() {{ :; }}
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
switch_admin_user_exec() {{
    local switch="$1"
    shift
    [[ "$switch" == clab-agentless-net-lab-leaf-1 ]]
    printf '%s\\n' "$*" >>"$CAPTURE"
    case "$*" in
        'nv config diff --output commands')
            if [[ -f "$STATE/pending" ]]; then cat "$STATE/pending"; fi
            ;;
        'nv config detach') rm -f "$STATE/pending" ;;
        *) return 2 ;;
    esac
}}
{helper}
discard_containerlab_stale_candidate clab-agentless-net-lab-leaf-1
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert not (state / "pending").exists()
    assert capture.read_text().splitlines() == [
        "nv config diff --output commands",
        "nv config detach",
        "nv config diff --output commands",
    ]


def test_clean_switch_needs_no_provider_key_reclaim(tmp_path):
    helper = (
        function_block("switch_nvue_diff", "assert_provider_key_survived")
        + "\n"
        + function_block("discard_containerlab_stale_candidate", "reclaim_containerlab_provider_keys")
        + "\n"
        + function_block("reclaim_containerlab_provider_keys", "install_containerlab_switch_provider_key")
    )
    state = tmp_path / "state"
    state.mkdir()
    (state / "keys").write_text("osac-agentless-e2e-admin\n")
    capture = tmp_path / "nvue-reclaim-commands.txt"
    script = f"""
set -euo pipefail
PROVIDER_NVUE_KEY_ID=osac_e2e_test
STATE={shlex.quote(str(state))}
CAPTURE={shlex.quote(str(capture))}
info() {{ :; }}
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
switch_admin_user_exec() {{
    local switch="$1"
    shift
    [[ "$switch" == clab-agentless-net-lab-leaf-1 ]]
    printf '%s\\n' "$*" >>"$CAPTURE"
    case "$*" in
        'nv config diff --output commands') ;;
        'nv show system aaa user cumulus ssh authorized-key --output json')
            jq -R -s 'split("\\n") | map(select(length > 0)) | map({{(.): {{type: "ssh-ed25519", key: "redacted"}}}}) | add // {{}}' "$STATE/keys"
            ;;
        *) return 2 ;;
    esac
}}
{helper}
reclaim_containerlab_provider_keys clab-agentless-net-lab-leaf-1
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert capture.read_text().splitlines() == [
        "nv config diff --output commands",
        "nv show system aaa user cumulus ssh authorized-key --output json",
    ]


def test_unrelated_nvue_candidate_blocks_provider_key_reclaim(tmp_path):
    helper = (
        function_block("switch_nvue_diff", "assert_provider_key_survived")
        + "\n"
        + function_block("discard_containerlab_stale_candidate", "reclaim_containerlab_provider_keys")
        + "\n"
        + function_block("reclaim_containerlab_provider_keys", "install_containerlab_switch_provider_key")
    )
    state = tmp_path / "state"
    state.mkdir()
    keys = state / "keys"
    keys.write_text("osac-agentless-e2e-admin\nosac_e2e_1793803069_1899008\n")
    (state / "pending").write_text("nv set interface swp9 bridge domain br_default\n")
    capture = tmp_path / "nvue-reclaim-commands.txt"
    script = f"""
set -euo pipefail
PROVIDER_NVUE_KEY_ID=osac_e2e_test
STATE={shlex.quote(str(state))}
CAPTURE={shlex.quote(str(capture))}
info() {{ :; }}
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
switch_admin_user_exec() {{
    local switch="$1"
    shift
    [[ "$switch" == clab-agentless-net-lab-leaf-1 ]]
    printf '%s\\n' "$*" >>"$CAPTURE"
    case "$*" in
        'nv config diff --output commands') cat "$STATE/pending" ;;
        *) return 2 ;;
    esac
}}
{helper}
reclaim_containerlab_provider_keys clab-agentless-net-lab-leaf-1
"""
    result = run_bash(tmp_path, script)

    assert result.returncode != 0
    assert "unrelated pending NVUE changes" in result.stderr
    assert capture.read_text().splitlines() == ["nv config diff --output commands"]
    assert keys.read_text().splitlines() == [
        "osac-agentless-e2e-admin",
        "osac_e2e_1793803069_1899008",
    ]


def test_vlan_snapshot_collects_switchd_reserved_range(tmp_path):
    helper_writer = function_block("write_agentless_e2e_helpers", "nvue_interface_config")
    snapshotter = function_block("snapshot_switch_vlan_state", "assert_new_vlans_avoid_baseline")
    run_dir = tmp_path / "run"
    run_dir.mkdir()
    manifest = run_dir / "switches.json"
    manifest.write_text(
        json.dumps({"switches": [{"name": "clab-agentless-net-lab-leaf-1"}]})
    )
    script = f"""
set -euo pipefail
TEMP_DIR={shlex.quote(str(run_dir))}
REPO_ROOT={shlex.quote(str(REPO_ROOT))}
SWITCH_MANIFEST_FILE={shlex.quote(str(manifest))}
info() {{ :; }}
die() {{ printf '%s\\n' "$*" >&2; exit 1; }}
switch_exec() {{
    local switch="$1"
    shift
    [[ "$switch" == clab-agentless-net-lab-leaf-1 ]]
    case "$1" in
        bridge) printf '%s\\n' "$BRIDGE_OUTPUT" ;;
        nv) printf '%s\\n' "$RESERVED_OUTPUT" ;;
        awk) printf '%s\\n' "$SWITCHD_OUTPUT" ;;
        *) return 2 ;;
    esac
}}
{helper_writer}
{snapshotter}
write_agentless_e2e_helpers
snapshot_switch_vlan_state
jq -e '.excluded_vlan_ids == ([1] + [range(3725; 4000)] + [range(4000; 4065)])' \
    "$SWITCH_VLAN_SNAPSHOT_FILE" >/dev/null
jq -e '.switches[0].switchd_reserved_vlan_output == "resv_vlan_range = 3725-3999"' \
    "$SWITCH_VLAN_SNAPSHOT_FILE" >/dev/null
"""
    result = run_bash(
        tmp_path,
        script,
        {
            "BRIDGE_OUTPUT": json.dumps([{"ifname": "br_default", "vlans": [{"vlan": 1}]}]),
            "RESERVED_OUTPUT": json.dumps(
                {"internal": {}, "l3-vni-vlan": {"begin": 4000, "end": 4064}}
            ),
            "SWITCHD_OUTPUT": "resv_vlan_range = 3725-3999",
        },
    )

    assert result.returncode == 0, result.stderr


def test_run_evidence_is_retained_after_failed_suite(tmp_path):
    helpers = function_block("write_run_evidence", "bmaas_host_state_file")
    run_dir = tmp_path / "evidence"
    run_dir.mkdir(mode=0o700)
    repo_root = str(REPO_ROOT)
    script = f"""
set -euo pipefail
RUN_DIR_CREATED=true
VLAN_E2E_RUN_DIR={shlex.quote(str(run_dir))}
SWITCH_MANIFEST_FILE={shlex.quote(str(tmp_path / 'missing-switches.json'))}
RUN_STARTED_AT_UTC=2026-10-15T09:00:00Z
CURRENT_STAGE=smoke-test
VLAN_E2E_SUITE=full
CURRENT_BRANCH=e2e
REPO_ROOT={shlex.quote(repo_root)}
AAP_PROJECT_GIT_BRANCH=agentless-net-cumulus-fixes
AAP_PROJECT_EXPECTED_REVISION=0123456789abcdef0123456789abcdef01234567
CUMULUS_VERSION=5.16.5
CUMULUS_VX_IMAGE=boxen-nvidia_cumulusvx:5.16.5
CUMULUS_IMAGE_ID=sha256:1234
CUMULUS_IMAGE_PROVENANCE_FILE=
CUMULUS_SSH_CONFIG_FILE=/tmp/unused-agentless-ssh-config
{helpers}
write_run_evidence 1 1
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    summary_path = run_dir / "summary.json"
    assert summary_path.is_file()
    summary = json.loads(summary_path.read_text())
    assert summary["exit_status"] == 1
    assert summary["cleanup_status"] == 1
    assert summary["failed_stage"] == "smoke-test"
    assert summary["switches"] == []
    assert summary_path.stat().st_mode & 0o777 == 0o600


def test_per_run_nvue_key_cleanup_preserves_admin_key(tmp_path):
    helpers = (
        function_block("switch_nvue_diff", "ensure_containerlab_net_node")
        + "\n"
        + function_block("remove_containerlab_switch_keys", "restore_containerlab_switch_access")
    )
    manifest = tmp_path / "switches.json"
    manifest.write_text(
        json.dumps({"switches": [{"name": "clab-agentless-net-lab-leaf-1"}]})
    )
    admin_config = json.dumps(
        {
            "osac-agentless-lab-admin": {"type": "ssh-ed25519", "key": "stale-adminblob"},
            "osac-agentless-e2e-admin": {"type": "ssh-ed25519", "key": "adminblob"},
        }
    )
    active_config = json.dumps(
        {
            "osac-agentless-lab-admin": {"type": "ssh-ed25519", "key": "stale-adminblob"},
            "osac-agentless-e2e-admin": {"type": "ssh-ed25519", "key": "adminblob"},
            "osac_e2e_test": {"type": "ssh-ed25519", "key": "providerblob"},
        }
    )
    script = f"""
set -euo pipefail
SWITCH_ACCESS_CONFIGURED=true
PROVIDER_NVUE_KEY_ID=osac_e2e_test
SWITCH_MANIFEST_FILE={shlex.quote(str(manifest))}
ACTIVE_KEYS={shlex.quote(active_config)}
ADMIN_KEYS={shlex.quote(admin_config)}
CANDIDATE_DIFF=
declare -A SWITCH_NVUE_KEY_INSTALLED_BY_RUN=([clab-agentless-net-lab-leaf-1]=true)
switch_admin_user_exec() {{
    local switch="$1"
    shift
    [[ "$switch" == clab-agentless-net-lab-leaf-1 ]]
    case "$*" in
        'nv config diff --output commands') printf '%s' "$CANDIDATE_DIFF"; [[ -z "$CANDIDATE_DIFF" ]] ;;
        'nv show system aaa user cumulus ssh authorized-key --output json') printf '%s' "$ACTIVE_KEYS" ;;
        'nv unset system aaa user cumulus ssh authorized-key osac_e2e_test')
            CANDIDATE_DIFF='nv unset system aaa user cumulus ssh authorized-key osac_e2e_test'
            ;;
        'nv config apply --assume-yes') ACTIVE_KEYS="$ADMIN_KEYS"; CANDIDATE_DIFF= ;;
        *) return 2 ;;
    esac
}}
{helpers}
remove_containerlab_switch_keys
[[ "${{SWITCH_NVUE_KEY_INSTALLED_BY_RUN[clab-agentless-net-lab-leaf-1]}}" == false ]]
jq -e 'has("osac-agentless-lab-admin") and has("osac-agentless-e2e-admin") and (has("osac_e2e_test") | not)' <<<"$ACTIVE_KEYS" >/dev/null
[[ -z "$CANDIDATE_DIFF" ]]
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr


def test_per_run_nvue_key_cleanup_preserves_unrelated_candidate_changes(tmp_path):
    helpers = (
        function_block("switch_nvue_diff", "ensure_containerlab_net_node")
        + "\n"
        + function_block("remove_containerlab_switch_keys", "restore_containerlab_switch_access")
    )
    manifest = tmp_path / "switches.json"
    manifest.write_text(
        json.dumps({"switches": [{"name": "clab-agentless-net-lab-leaf-1"}]})
    )
    script = f"""
set -euo pipefail
SWITCH_ACCESS_CONFIGURED=true
PROVIDER_NVUE_KEY_ID=osac_e2e_test
SWITCH_MANIFEST_FILE={shlex.quote(str(manifest))}
CANDIDATE_DIFF='nv set system hostname preserved'
declare -A SWITCH_NVUE_KEY_INSTALLED_BY_RUN=([clab-agentless-net-lab-leaf-1]=true)
switch_admin_user_exec() {{
    local switch="$1"
    shift
    [[ "$switch" == clab-agentless-net-lab-leaf-1 ]]
    [[ "$*" == 'nv config diff --output commands' ]]
    printf '%s' "$CANDIDATE_DIFF"
    [[ -z "$CANDIDATE_DIFF" ]]
}}
{helpers}
if remove_containerlab_switch_keys; then exit 1; fi
[[ "$CANDIDATE_DIFF" == 'nv set system hostname preserved' ]]
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert "preserving them and the provider key" in result.stderr


def test_local_trunk_setup_uses_admin_key_and_checks_provider_key():
    setup = function_block("configure_containerlab_fabric", "write_provider_inventory")
    provider_check = function_block("prepare_containerlab_switches", "configure_containerlab_fabric")

    assert '--private-key "$CUMULUS_LAB_ADMIN_KEY"' in setup
    assert '--private-key "$SSH_PRIVATE_KEY_FILE"' not in setup
    assert "switch_provider_user_exec \"$switch\"" in provider_check


def test_trunk_initialization_precedes_the_suite_start():
    lab_prep = SOURCE.index('step "STEP 4 OF 5: Initializing provider and fabric"')
    trunk_setup = SOURCE.index("\nconfigure_containerlab_fabric\n", lab_prep)
    suite_start = SOURCE.index('step "STEP 5 OF 5: Running the ${VLAN_E2E_SUITE} E2E suite"')
    suite_dispatch = SOURCE.index('case "$VLAN_E2E_SUITE" in', suite_start)

    assert lab_prep < trunk_setup < suite_start < suite_dispatch


def test_dhcp_client_switch_attachment_uses_production_aap_jobs():
    assert 'run_agentless_net_aap_job apply_network_attachment' in SOURCE
    assert 'run_agentless_net_aap_job query_dhcp_lease' in SOURCE
    assert 'run_agentless_net_aap_job delete_network_attachment' in SOURCE
    assert 'configure_client_access_port' not in SOURCE
    assert 'nv set interface "$CLIENT_SWITCH_PORT"' not in SOURCE
    assert 'nv unset interface "$CLIENT_SWITCH_PORT"' not in SOURCE


def test_provider_inventory_keeps_bmaas_port_mapping_for_aap_jobs(tmp_path):
    inventory = REPO_ROOT / "tests/e2e/agentless_net/lab/inventory.yml"

    result, output_path, manifest_path = render_provider_inventory(tmp_path, inventory)

    assert result.returncode == 0, result.stderr
    rendered = yaml.safe_load(output_path.read_text())
    inventory_vars = rendered["all"]["vars"]
    assert inventory_vars["agentless_net_provisioning_network"] == {
        "name": "agentless-provisioning",
        "vlan_id": 1,
    }
    assert inventory_vars["agentless_net_host_ports"] == {
        "osac-e2e-a1": {"eth0": {"switch": "clab-agentless-net-lab-leaf-1", "port": "swp2"}},
        "osac-e2e-a2": {"eth0": {"switch": "clab-agentless-net-lab-leaf-2", "port": "swp2"}},
        "osac-e2e-b1": {"eth0": {"switch": "clab-agentless-net-lab-leaf-2", "port": "swp3"}},
    }
    manifest = json.loads(manifest_path.read_text())
    trunk_ports = {switch["name"]: set(switch["trunk_ports"]) for switch in manifest["switches"]}
    for host in inventory_vars["agentless_net_host_ports"].values():
        for mapping in host.values():
            assert mapping["port"] not in trunk_ports[mapping["switch"]]


def test_provider_inventory_rejects_duplicate_bmaas_port_claims(tmp_path):
    source = yaml.safe_load(
        (REPO_ROOT / "tests/e2e/agentless_net/lab/inventory.yml").read_text()
    )
    source["all"]["vars"]["agentless_net_host_ports"]["osac-e2e-a2"]["eth0"] = {
        "switch": "clab-agentless-net-lab-leaf-1",
        "port": "swp2",
    }
    inventory = tmp_path / "duplicate-inventory.yml"
    inventory.write_text(yaml.safe_dump(source, sort_keys=False))

    result, _, _ = render_provider_inventory(tmp_path, inventory)

    assert result.returncode != 0
    assert "must not be assigned more than once" in result.stderr


def test_provider_inventory_merges_inspected_bmaas_hosts(tmp_path: Path) -> None:
    bmaas_ports = tmp_path / "bmaas-host-ports.json"
    bmaas_ports.write_text(
        json.dumps(
            {
                "virtual-bmh-test-01": {
                    "data-0": {"switch": "clab-agentless-net-lab-leaf-1", "port": "swp5"}
                },
                "virtual-bmh-test-02": {
                    "data-0": {"switch": "clab-agentless-net-lab-leaf-2", "port": "swp5"}
                },
            }
        )
    )

    result, output_path, _ = render_provider_inventory(
        tmp_path, REPO_ROOT / "tests/e2e/agentless_net/lab/inventory.yml", bmaas_ports
    )

    assert result.returncode == 0, result.stderr
    rendered = yaml.safe_load(output_path.read_text())
    ports = rendered["all"]["vars"]["agentless_net_host_ports"]
    assert ports["virtual-bmh-test-01"]["data-0"] == {
        "switch": "clab-agentless-net-lab-leaf-1",
        "port": "swp5",
    }
    assert ports["virtual-bmh-test-02"]["data-0"]["switch"] == "clab-agentless-net-lab-leaf-2"
    assert rendered["all"]["vars"]["agentless_net_bmaas_switch_ports"] == {
        "clab-agentless-net-lab-leaf-1": ["swp5"],
        "clab-agentless-net-lab-leaf-2": ["swp5"],
    }


def test_provider_inventory_upgrade_accepts_matching_legacy_switch_inventory(tmp_path):
    source_inventory = REPO_ROOT / "tests/e2e/agentless_net/lab/inventory.yml"
    rendered_result, expected_path, _ = render_provider_inventory(tmp_path, source_inventory)
    assert rendered_result.returncode == 0, rendered_result.stderr
    expected_inventory = expected_path.read_text()
    legacy = yaml.safe_load(expected_inventory)
    legacy_vars = legacy["all"]["vars"]
    legacy_vars.pop("agentless_net_provisioning_network")
    legacy_vars.pop("agentless_net_host_ports")
    legacy_inventory = yaml.safe_dump(legacy, sort_keys=False)
    configmap = json.dumps(
        {"data": {"AGENTLESS_NET_VN_INVENTORY": legacy_inventory}}
    )

    helper = function_block("write_provider_inventory", "sync_aap_project_revision")
    marker = "<<'PY'\n"
    first_start = helper.index(marker) + len(marker)
    first_end = helper.index("\nPY\n", first_start)
    second_start = helper.index(marker, first_end) + len(marker)
    second_end = helper.index("\nPY\n", second_start)
    migration = helper[second_start:second_end]
    backup_path = tmp_path / "inventory-backup.json"
    patch_path = tmp_path / "inventory-patch.json"
    script = f"""
set -euo pipefail
python3 - {shlex.quote(configmap)} {shlex.quote(expected_inventory)} \
    {shlex.quote(str(backup_path))} {shlex.quote(str(patch_path))} <<'PY'
{migration}
PY
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    backup = json.loads(backup_path.read_text())
    assert backup["original_inventory"] == legacy_inventory
    assert backup["expected_inventory"] == expected_inventory

    invalid_legacy = yaml.safe_load(legacy_inventory)
    invalid_legacy["all"]["children"]["switches"]["hosts"][
        "clab-agentless-net-lab-leaf-2"
    ]["ansible_host"] = "192.168.162.99"
    invalid_configmap = json.dumps(
        {
            "data": {
                "AGENTLESS_NET_VN_INVENTORY": yaml.safe_dump(
                    invalid_legacy, sort_keys=False
                )
            }
        }
    )
    script = f"""
set -euo pipefail
python3 - {shlex.quote(invalid_configmap)} {shlex.quote(expected_inventory)} \
    {shlex.quote(str(backup_path))} {shlex.quote(str(patch_path))} <<'PY'
{migration}
PY
"""
    result = run_bash(tmp_path, script)

    assert result.returncode != 0
    assert "not the known legacy inventory" in result.stderr


def test_provider_inventory_upgrade_accepts_current_inventory_without_bmaas_hosts(
    tmp_path,
):
    source_inventory = REPO_ROOT / "tests/e2e/agentless_net/lab/inventory.yml"
    existing_result, existing_path, _ = render_provider_inventory(
        tmp_path, source_inventory
    )
    assert existing_result.returncode == 0, existing_result.stderr
    existing_inventory = existing_path.read_text()
    bmaas_ports = tmp_path / "bmaas-ports.json"
    bmaas_ports.write_text(
        json.dumps(
            {
                "virtual-bmh-test-01": {
                    "data-0": {
                        "switch": "clab-agentless-net-lab-leaf-1",
                        "port": "swp5",
                    }
                },
                "virtual-bmh-test-02": {
                    "data-0": {
                        "switch": "clab-agentless-net-lab-leaf-2",
                        "port": "swp5",
                    }
                },
            }
        )
    )
    rendered_result, expected_path, _ = render_provider_inventory(
        tmp_path, source_inventory, bmaas_ports
    )
    assert rendered_result.returncode == 0, rendered_result.stderr
    expected_inventory = expected_path.read_text()
    configmap = json.dumps(
        {"data": {"AGENTLESS_NET_VN_INVENTORY": existing_inventory}}
    )

    helper = function_block("write_provider_inventory", "sync_aap_project_revision")
    marker = "<<'PY'\n"
    first_start = helper.index(marker) + len(marker)
    first_end = helper.index("\nPY\n", first_start)
    second_start = helper.index(marker, first_end) + len(marker)
    second_end = helper.index("\nPY\n", second_start)
    migration = helper[second_start:second_end]
    backup_path = tmp_path / "inventory-backup.json"
    patch_path = tmp_path / "inventory-patch.json"
    script = f"""
set -euo pipefail
python3 - {shlex.quote(configmap)} {shlex.quote(expected_inventory)} \
    {shlex.quote(str(backup_path))} {shlex.quote(str(patch_path))} <<'PY'
{migration}
PY
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    backup = json.loads(backup_path.read_text())
    assert backup["original_inventory"] == existing_inventory
    assert backup["expected_inventory"] == expected_inventory

    drifted = yaml.safe_load(existing_inventory)
    drifted["all"]["vars"]["agentless_net_bmaas_switch_ports"][
        "clab-agentless-net-lab-leaf-1"
    ] = ["swp4"]
    drifted_configmap = json.dumps(
        {"data": {"AGENTLESS_NET_VN_INVENTORY": yaml.safe_dump(drifted, sort_keys=False)}}
    )
    script = f"""
set -euo pipefail
python3 - {shlex.quote(drifted_configmap)} {shlex.quote(expected_inventory)} \
    {shlex.quote(str(backup_path))} {shlex.quote(str(patch_path))} <<'PY'
{migration}
PY
"""
    result = run_bash(tmp_path, script)

    assert result.returncode != 0
    assert "not the known legacy inventory" in result.stderr


BMAAS_SUITE_HARNESS = r"""
set -euo pipefail
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
info() { :; }
sleep() { :; }
ssh-keygen() {
    local path=""
    while (($#)); do case "$1" in -f) path="$2"; shift 2 ;; *) shift ;; esac; done
    printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITESTKEY test\n' >"${path}.pub"
    : >"$path"
}
source @@RUNNER@@
OSAC_TENANT=agentless-lab
OSAC_NAMESPACE=agentless-lab
TEMP_DIR="$(mktemp -d)"
CLI_BIN=/bin/true
CLI_CONFIG_DIR="$(mktemp -d)"
CALLS=@@CALLS@@
SUBNET_JSON=@@SUBNET_JSON@@
BMI_JSON=@@BMI_JSON@@
CR_JSON=@@CR_JSON@@
BMH_JSON=@@BMH_JSON@@
HOSTS_JSON=@@HOSTS_JSON@@
BMI_ID=@@BMI_ID@@
IMAGE_ID=bm-image-1
TYPE_ID=bm-type-1
CATALOG_ID=bm-catalog-1
BMAAS_INSTANCE_WAIT_ATTEMPTS=2
BMAAS_REMOVAL_WAIT_ATTEMPTS=2
BMAAS_INSTANCE_WAIT_DELAY=0
BMAAS_REMOVAL_WAIT_DELAY=0
hosts_file="$(mktemp)"
printf '%s\n' "$HOSTS_JSON" >"$hosts_file"
bmaas_host_state_file() { printf '%s\n' "$hosts_file"; }
bmi_gone="$(mktemp)"
rm -f "$bmi_gone"
bmaas_private_cli_login() { printf 'private-login\n' >>"$CALLS"; }
seed_quota_defaults() { :; }
bmaas_private_cli() {
    printf 'private|%s\n' "$*" >>"$CALLS"
    case "$*" in
        *"create diskimage"*) printf "Created disk image '%s'.\n" "$IMAGE_ID" ;;
        *"create baremetalinstancetype"*) printf "Created bare metal instance type '%s'.\n" "$TYPE_ID" ;;
        *"create baremetalinstancecatalogitem"*)
            printf "Created bare metal instance catalog item '%s'.\n" "$CATALOG_ID" ;;
        *" get baremetalinstancecatalogitem "*) printf '{"metadata":{"name":"agentless-bmaas-fixed-catalog"}}\n' ;;
        *" get baremetalinstancetype "*) printf '{"metadata":{"name":"agentless-bmaas-fixed-type"}}\n' ;;
        *" get diskimage "*) printf '{"metadata":{"name":"agentless-bmaas-fixed-image"}}\n' ;;
        *" delete "*) : ;;
        *) return 1 ;;
    esac
}
bmaas_cli() {
    printf 'public|%s\n' "$*" >>"$CALLS"
    case "$*" in
        "get subnets -o json") printf '%s\n' "$SUBNET_JSON" ;;
        "create secret "*) printf "Created secret 'agentless-bmaas-fixed-key' (ID: secret-1).\n" ;;
        "create baremetalinstance "*) printf "Created bare metal instance '%s'.\n" "$BMI_ID" ;;
        "get baremetalinstances $BMI_ID -o json")
            if [[ -f "$bmi_gone" ]]; then printf '[]\n'; else printf '%s\n' "$BMI_JSON"; fi ;;
        "delete baremetalinstance $BMI_ID") : >"$bmi_gone" ;;
        "get secret "*) printf '{"metadata":{"name":"agentless-bmaas-fixed-key"}}\n' ;;
        "delete secret "*) : ;;
        *) return 1 ;;
    esac
}
oc() {
    printf 'oc|%s\n' "$*" >>"$CALLS"
    case "$*" in
        *"label baremetalhost "*) : ;;
        *"get baremetalhost "*)
            if [[ "$*" == *jsonpath* ]]; then printf 'available'; else printf '%s\n' "$BMH_JSON"; fi ;;
        *"get baremetalinstances -A"*)
            if [[ "$*" == *jsonpath* ]]; then :; else printf '%s\n' "$CR_JSON"; fi ;;
        *) return 1 ;;
    esac
}
bmaas_write_evidence() { printf 'evidence|%s\n' "$1" >>"$CALLS"; }
run_bmaas_suite
cat "$VLAN_E2E_RUN_DIR/agentless-bmaas.json"
"""


def bmaas_suite_script(
    tmp_path: Path,
    *,
    instance_ip: str = "10.200.1.5",
    subnet_ref: str = "subnet-1",
) -> tuple[str, Path, dict[str, str]]:
    calls = tmp_path / "calls.log"
    subnet = {
        "id": "subnet-1",
        "metadata": {"name": "default-ipv4"},
        "spec": {"ipv4_cidr": "10.200.0.0/20", "virtual_network": {"name": "default"}},
        "status": {"state": "SUBNET_STATE_READY"},
    }
    instance = [
        {
            "metadata": {"name": "agentless-bmaas-fixed-bmi", "tenant": "agentless-lab"},
            "status": {
                "state": "BARE_METAL_INSTANCE_STATE_RUNNING",
                "network_attachment_statuses": [
                    {"interface": "data-0", "subnet_ref": subnet_ref, "ip_address": instance_ip}
                ],
            },
        }
    ]
    cr = {
        "items": [
            {
                "metadata": {
                    "name": "bmi-bm-bmi-1",
                    "labels": {"osac.openshift.io/baremetalinstance-uuid": "bm-bmi-1"},
                    "annotations": {"osac.openshift.io/tenant": "agentless-lab"},
                },
                "spec": {"externalHostID": "host-inventory/virtual-bmh-test"},
            }
        ]
    }
    bmh = {
        "metadata": {
            "annotations": {
                "osac.openshift.io/interface-macs": json.dumps({"data-0": "52:54:00:aa:bb:01"})
            }
        },
        "status": {"hardware": {"nics": [{"name": "data-0", "mac": "52:54:00:aa:bb:01"}]}},
    }
    hosts = {"hosts": [{"name": "virtual-bmh-test", "fabric_mac": "52:54:00:aa:bb:01"}]}
    replacements = {
        "@@RUNNER@@": shlex.quote(str(BMAAS_RUNNER)),
        "@@CALLS@@": shlex.quote(str(calls)),
        "@@SUBNET_JSON@@": shlex.quote(json.dumps(subnet)),
        "@@BMI_JSON@@": shlex.quote(json.dumps(instance)),
        "@@CR_JSON@@": shlex.quote(json.dumps(cr)),
        "@@BMH_JSON@@": shlex.quote(json.dumps(bmh)),
        "@@HOSTS_JSON@@": shlex.quote(json.dumps(hosts)),
        "@@BMI_ID@@": shlex.quote("bm-bmi-1"),
    }
    script = BMAAS_SUITE_HARNESS
    for marker, value in replacements.items():
        script = script.replace(marker, value)
    run_dir = tmp_path / "run"
    run_dir.mkdir()
    environment = {
        "VLAN_E2E_BMAAS_LIBRARY": "true",
        "OSAC_BMAAS_RUN_LABEL": "fixed",
        "VLAN_E2E_RUN_DIR": str(run_dir),
    }
    return script, calls, environment


def test_bmaas_ipv4_cidr_helpers_accept_only_the_tenant_subnet(tmp_path):
    result = run_bash(
        tmp_path,
        f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\n' "$*" >&2; exit 1; }}
info() {{ :; }}
source {shlex.quote(str(BMAAS_RUNNER))}
for address in 10.200.0.1 10.200.15.254 10.200.7.7; do
    bmaas_ipv4_in_cidr "$address" 10.200.0.0/20 || {{ echo "rejected $address"; exit 1; }}
done
for address in 10.199.255.255 10.208.0.0 10.200.0.0/33 300.200.0.1 not-an-address; do
    if bmaas_ipv4_in_cidr "$address" 10.200.0.0/20; then echo "accepted $address"; exit 1; fi
done
bmaas_ipv4_to_int 10.200.0.1 >/dev/null
if bmaas_ipv4_to_int 10.200.0.256 >/dev/null; then echo "accepted invalid octet"; exit 1; fi
echo helpers-ok
""",
        env={"VLAN_E2E_BMAAS_LIBRARY": "true"},
    )

    assert result.returncode == 0, result.stderr
    assert "helpers-ok" in result.stdout


def test_bmaas_runner_uses_the_tenant_default_subnet_and_no_pytest_tenants():
    assert "uv run pytest" not in BMAAS_SOURCE
    assert "tenant1" not in BMAAS_SOURCE
    assert "tenant2" not in BMAAS_SOURCE
    assert "get subnets -o json" in BMAAS_SOURCE
    assert '--network-attachment "subnet=${BMAAS_SUBNET_ID},interface=data-0,primary"' in BMAAS_SOURCE
    assert "BARE_METAL_INSTANCE_STATE_RUNNING" in BMAAS_SOURCE
    assert "bmaas_ipv4_in_cidr" in BMAAS_SOURCE
    assert "bmaas_private_cli_login" in BMAAS_SOURCE
    assert "predates the shell-runner schema" in BMAAS_SOURCE


def test_bmaas_runner_defines_suite_functions_outside_library_mode():
    guard = BMAAS_SOURCE.index('if [[ "${VLAN_E2E_BMAAS_LIBRARY:-false}" == true ]]; then')
    for definition in (
        "\nbmaas_journal_path() {",
        "\nbmaas_create_instance() {",
        "\nrun_bmaas_suite() {",
        "\nrun_bmaas_cleanup() {",
    ):
        assert definition in BMAAS_SOURCE, definition
        assert BMAAS_SOURCE.index(definition) < guard, definition


def test_bmaas_private_session_is_limited_to_the_shared_inputs():
    assert "oc create token admin -n ${OSAC_NAMESPACE} --duration=1h --as system:admin" in BMAAS_SOURCE
    assert 'login --private "$api"' in BMAAS_SOURCE
    # The public tenant identity keeps the least privilege for the instance.
    assert '"$CLI_BIN" --config "$CLI_CONFIG_DIR" --tenant "$OSAC_TENANT" "$@"' in BMAAS_SOURCE


def test_bmaas_suite_provisions_one_instance_on_the_default_subnet(tmp_path):
    script, calls, environment = bmaas_suite_script(tmp_path)

    result = run_bash(tmp_path, script, env=environment)

    assert result.returncode == 0, result.stderr
    lines = calls.read_text().splitlines()
    create_instance = next(line for line in lines if "create baremetalinstance " in line)
    assert "public|create baremetalinstance " in create_instance
    assert "--catalog-item agentless-bmaas-fixed-catalog" in create_instance
    assert "--instance-type agentless-bmaas-fixed-type" in create_instance
    assert "--ssh-key agentless-bmaas-fixed-key" in create_instance
    assert "--disk-image agentless-bmaas-fixed-image" in create_instance
    assert "--set disk_image.shared=true" in create_instance
    pin = next(line for line in lines if "label baremetalhost " in line)
    assert "osac.openshift.io/vlan-e2e-host=agentless-lab" in pin
    create_type = next(line for line in lines if "create baremetalinstancetype " in line)
    assert "--host-label osac.openshift.io/vlan-e2e-host=agentless-lab" in create_type
    assert "--published" in BMAAS_SOURCE
    assert "--network-attachment subnet=subnet-1,interface=data-0,primary" in create_instance
    assert "--security-groups" not in create_instance

    deletes = [line for line in lines if "delete " in line]
    deleted_kinds = [line.split("delete ", 1)[1].split()[0] for line in deletes]
    assert deleted_kinds == [
        "baremetalinstance",
        "baremetalinstancecatalogitem",
        "secret",
        "baremetalinstancetype",
        "diskimage",
    ]

    journal = json.loads(result.stdout[result.stdout.index("{") :])
    assert journal["prefix"] == "agentless-bmaas-fixed"
    assert journal["tenant"] == "agentless-lab"
    assert journal["subnet"] == {"id": "subnet-1", "name": "default-ipv4", "cidr": "10.200.0.0/20"}
    assert journal["bmi"]["ip_address"] == "10.200.1.5"
    assert journal["cleaned"] is True
    assert journal["cleanup_errors"] == []


def test_bmaas_suite_accepts_a_subnet_name_in_the_attachment_status(tmp_path):
    script, _, environment = bmaas_suite_script(tmp_path, subnet_ref="default-ipv4")

    result = run_bash(tmp_path, script, env=environment)

    assert result.returncode == 0, result.stderr
    assert '"ip_address": "10.200.1.5"' in result.stdout


def test_bmaas_suite_preserves_resources_when_the_address_is_outside_the_subnet(tmp_path):
    script, calls, environment = bmaas_suite_script(tmp_path, instance_ip="10.208.0.9")

    result = run_bash(tmp_path, script, env=environment)

    assert result.returncode != 0
    assert "outside the tenant Subnet 10.200.0.0/20" in result.stderr
    assert "delete " not in calls.read_text()


def test_bmaas_journal_load_reads_an_uncleaned_journal(tmp_path):
    journal = tmp_path / "agentless-bmaas.json"
    journal.write_text(
        json.dumps(
            {
                "prefix": "agentless-bmaas-fixed",
                "run_label": "fixed",
                "subnet": {"id": "subnet-1", "name": "default-ipv4", "cidr": "10.200.0.0/20"},
                "inputs": {
                    "disk_image": {"id": "image-1", "name": "agentless-bmaas-fixed-image"},
                    "instance_type": {"id": "type-1", "name": "agentless-bmaas-fixed-type"},
                    "secret": {"name": "agentless-bmaas-fixed-key"},
                    "catalog_item": {"id": "catalog-1", "name": "agentless-bmaas-fixed-catalog"},
                },
                "bmi": {"id": "bmi-1"},
                "cleaned": False,
                "cleanup_errors": ["previous failure"],
            }
        )
    )
    result = run_bash(
        tmp_path,
        f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ :; }}
source {shlex.quote(str(BMAAS_RUNNER))}
bmaas_journal_load {shlex.quote(str(journal))}
printf 'cleaned=%s label=%s image=%s errors=%s\\n' \
    "$BMAAS_CLEANED" "$BMAAS_RUN_LABEL" "$BMAAS_DISK_IMAGE_ID" "${{BMAAS_CLEANUP_ERRORS[*]}}"
""",
        env={"VLAN_E2E_BMAAS_LIBRARY": "true"},
    )

    assert result.returncode == 0, result.stderr
    assert "cleaned=false" in result.stdout
    assert "label=fixed" in result.stdout
    assert "image=image-1" in result.stdout
    assert "errors=previous failure" in result.stdout


def test_bmaas_cleanup_refuses_an_instance_outside_the_run_prefix(tmp_path):
    result = run_bash(
        tmp_path,
        f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\n' "$*" >&2; exit 1; }}
info() {{ :; }}
source {shlex.quote(str(BMAAS_RUNNER))}
OSAC_TENANT=agentless-lab
BMAAS_PREFIX=agentless-bmaas-fixed
CALLS="$(mktemp)"
bmaas_instance_json() {{ printf '%s\n' '{{"metadata":{{"name":"another-tenant-bmi","tenant":"agentless-lab"}}}}'; }}
bmaas_cli() {{ printf 'delete|%s\n' "$*" >>"$CALLS"; }}
if bmaas_delete_instance bm-bmi-1; then echo "accepted foreign instance"; exit 1; fi
if [[ -s "$CALLS" ]]; then echo "deleted foreign instance"; exit 1; fi
echo guard-ok
""",
        env={"VLAN_E2E_BMAAS_LIBRARY": "true"},
    )

    assert result.returncode == 0, result.stderr
    assert "guard-ok" in result.stdout


def test_bmaas_cleanup_attempts_every_input_and_records_all_leftovers(tmp_path):
    result = run_bash(
        tmp_path,
        f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ :; }}
source {shlex.quote(str(BMAAS_RUNNER))}
BMAAS_PREFIX=agentless-bmaas-fixed
BMAAS_BMI_ID=bm-bmi-1
BMAAS_CATALOG_NAME=agentless-bmaas-fixed-catalog
BMAAS_SECRET_NAME=agentless-bmaas-fixed-key
BMAAS_INSTANCE_TYPE_NAME=agentless-bmaas-fixed-type
BMAAS_DISK_IMAGE_NAME=agentless-bmaas-fixed-image
BMAAS_CLEANED=false
CALLS="$(mktemp)"
bmaas_delete_instance() {{ printf 'delete|instance\\n' >>"$CALLS"; return 0; }}
bmaas_wait_for_bmh_available() {{ return 0; }}
bmaas_delete_shared_input() {{
    printf 'delete|shared-%s\\n' "$1" >>"$CALLS"
    [[ "$1" != baremetalinstancecatalogitem ]]
}}
bmaas_delete_tenant_input() {{ printf 'delete|tenant-%s\\n' "$1" >>"$CALLS"; return 0; }}
bmaas_journal_write() {{ :; }}
if bmaas_cleanup_resources; then echo "cleanup reported success"; exit 1; fi
cat "$CALLS"
printf 'errors:%s\\n' "${{BMAAS_CLEANUP_ERRORS[*]}}"
""",
        env={"VLAN_E2E_BMAAS_LIBRARY": "true"},
    )

    assert result.returncode == 0, result.stderr
    assert "delete|instance" in result.stdout
    assert "delete|shared-baremetalinstancecatalogitem" in result.stdout
    assert "delete|tenant-secret" in result.stdout
    assert "delete|shared-baremetalinstancetype" in result.stdout
    assert "delete|shared-diskimage" in result.stdout
    assert "catalog item agentless-bmaas-fixed-catalog remains" in result.stdout


def test_bmaas_cleanup_stops_after_the_instance_when_deletion_fails(tmp_path):
    result = run_bash(
        tmp_path,
        f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\n' "$*" >&2; exit 1; }}
info() {{ :; }}
source {shlex.quote(str(BMAAS_RUNNER))}
BMAAS_PREFIX=agentless-bmaas-fixed
BMAAS_BMI_ID=bm-bmi-1
BMAAS_BMH_NAME=virtual-bmh-test
BMAAS_BMH_NAMESPACE=host-inventory
BMAAS_CATALOG_NAME=agentless-bmaas-fixed-catalog
BMAAS_SECRET_NAME=agentless-bmaas-fixed-key
BMAAS_INSTANCE_TYPE_NAME=agentless-bmaas-fixed-type
BMAAS_DISK_IMAGE_NAME=agentless-bmaas-fixed-image
BMAAS_CLEANED=false
CALLS="$(mktemp)"
bmaas_delete_instance() {{ printf 'delete|instance\n' >>"$CALLS"; return 1; }}
bmaas_wait_for_bmh_available() {{ printf 'delete|bmh\n' >>"$CALLS"; return 0; }}
bmaas_delete_shared_input() {{ printf 'delete|shared-%s\n' "$1" >>"$CALLS"; return 0; }}
bmaas_delete_tenant_input() {{ printf 'delete|tenant-%s\n' "$1" >>"$CALLS"; return 0; }}
bmaas_journal_write() {{ :; }}
if bmaas_cleanup_resources; then echo "cleanup reported success"; exit 1; fi
cat "$CALLS"
echo errors:",${{BMAAS_CLEANUP_ERRORS[*]}}"
""",
        env={"VLAN_E2E_BMAAS_LIBRARY": "true"},
    )

    assert result.returncode == 0, result.stderr
    assert "delete|instance" in result.stdout
    assert "delete|shared-" not in result.stdout
    assert "delete|tenant-" not in result.stdout
    assert "BareMetalInstance bm-bmi-1 did not finish deleting" in result.stdout


def test_aap_ca_bundle_combines_osac_and_default_ingress_cas(tmp_path):
    helper = function_block("prepare_aap_ca_bundle", "sync_aap_project_revision")
    osac_ca = "-----BEGIN CERTIFICATE-----\nOSAC-CA\n-----END CERTIFICATE-----\n"
    ingress_ca = "-----BEGIN CERTIFICATE-----\nINGRESS-CA\n-----END CERTIFICATE-----\n"
    osac_config = json.dumps({"data": {"bundle.pem": osac_ca}})
    ingress_config = json.dumps({"data": {"ca-bundle.crt": ingress_ca}})
    ca_file = tmp_path / "combined-ca.pem"
    script = f"""
set -euo pipefail
TEMP_DIR={shlex.quote(str(tmp_path))}
OSAC_NAMESPACE=agentless-lab
AAP_API_CA_FILE={shlex.quote(str(ca_file))}
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
oc() {{
    case "$*" in
        'get configmap ca-bundle -n agentless-lab -o json') printf '%s' {shlex.quote(osac_config)} ;;
        'get configmap default-ingress-cert -n openshift-config-managed -o json') printf '%s' {shlex.quote(ingress_config)} ;;
        *) return 2 ;;
    esac
}}
{helper}
prepare_aap_ca_bundle
"""

    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert ca_file.read_text() == osac_ca.strip() + "\n" + ingress_ca.strip() + "\n"
    assert ca_file.stat().st_mode & 0o777 == 0o600


def test_wait_for_existing_provider_deletions_before_suite(tmp_path):
    helper = function_block(
        "wait_for_existing_provider_deletions", "restore_provider_inventory_config"
    )
    query_marker = tmp_path / "pending-seen"
    script = f"""
set -euo pipefail
NETWORKING_NAMESPACE=agentless-lab
PREEXISTING_PROVIDER_CLEANUP_PENDING=true
QUERY_MARKER={shlex.quote(str(query_marker))}
oc() {{
    [[ "$*" == 'get externalippools,subnets,virtualnetworks -n agentless-lab -o json' ]]
    if [[ ! -e "$QUERY_MARKER" ]]; then
        touch "$QUERY_MARKER"
        printf '%s' '{{"items":[{{"kind":"ExternalIPPool","metadata":{{"name":"stale-pool","deletionTimestamp":"now","finalizers":["pool-finalizer"]}}}}]}}'
    else
        printf '%s' '{{"items":[]}}'
    fi
}}
sleep() {{ SECONDS=$((SECONDS + 5)); }}
info() {{ :; }}
{helper}
wait_for_existing_provider_deletions
[[ "$PREEXISTING_PROVIDER_CLEANUP_PENDING" == false ]]
"""

    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert query_marker.exists()


def test_pending_provider_deletions_preserve_recovery_access_on_timeout(tmp_path):
    helper = function_block(
        "wait_for_existing_provider_deletions", "restore_provider_inventory_config"
    )
    script = f"""
set -euo pipefail
SECONDS=0
NETWORKING_NAMESPACE=agentless-lab
PREEXISTING_PROVIDER_CLEANUP_PENDING=false
oc() {{
    printf '%s' '{{"items":[{{"kind":"ExternalIPPool","metadata":{{"name":"stale-pool","deletionTimestamp":"now","finalizers":["pool-finalizer"]}}}}]}}'
}}
sleep() {{ SECONDS=$((SECONDS + 601)); }}
info() {{ :; }}
{helper}
if wait_for_existing_provider_deletions; then exit 1; fi
[[ "$PREEXISTING_PROVIDER_CLEANUP_PENDING" == true ]]
"""

    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert "existing AgentlessNet provider resources remain in deletion" in result.stderr


def test_generic_network_attachment_tasks_need_no_aap_kubernetes_credential() -> None:
    assert 'run_agentless_net_aap_job apply_network_attachment' in SOURCE
    assert 'run_agentless_net_aap_job query_dhcp_lease' in SOURCE
    assert 'run_agentless_net_aap_job delete_network_attachment' in SOURCE
    assert 'configure_aap_subnet_reader' not in SOURCE
    assert 'cleanup_aap_subnet_reader' not in SOURCE
    assert 'vlan-e2e-subnet-reader' not in SOURCE
    assert 'create serviceaccount' not in SOURCE
    assert 'network_attachment_macs' not in SOURCE
    assert '.status.taskInput' in SOURCE
    assert 'status.jobs' in SOURCE


def test_shared_lab_subnet_ipam_uses_fabric_and_guest_ingress_ranges(tmp_path: Path) -> None:
    helpers = function_block("shared_lab_subnet_ipam", "assert_subnet_state")
    slash_24 = {
        "gateway_ipv4": "10.250.0.1",
        "overlay_ipv4_cidrs": [],
        "physical_ipv4_cidrs": ["10.250.0.0/25", "10.250.0.128/26"],
        "lb_vip_ipv4_cidrs": ["10.250.0.192/26"],
    }
    slash_26 = {
        "gateway_ipv4": "10.250.1.1",
        "overlay_ipv4_cidrs": [],
        "physical_ipv4_cidrs": ["10.250.1.0/27", "10.250.1.32/28"],
        "lb_vip_ipv4_cidrs": ["10.250.1.48/28"],
    }
    script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
{helpers}
shared_lab_subnet_ipam 10.250.0.0/24
shared_lab_subnet_ipam 10.250.1.0/26
assert_shared_lab_subnet_ipam 10.250.0.0/24 {shlex.quote(json.dumps(slash_24))}
assert_shared_lab_subnet_ipam 10.250.1.0/26 {shlex.quote(json.dumps(slash_26))}
"""

    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    outputs = [json.loads(line) for line in result.stdout.splitlines()]
    assert outputs == [slash_24, slash_26]

    old_all_physical = {
        "gateway_ipv4": "10.250.0.1",
        "overlay_ipv4_cidrs": [],
        "physical_ipv4_cidrs": ["10.250.0.0/24"],
        "lb_vip_ipv4_cidrs": [],
    }
    rejected = run_bash(
        tmp_path,
        f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
{helpers}
assert_shared_lab_subnet_ipam 10.250.0.0/24 {shlex.quote(json.dumps(old_all_physical))}
""",
    )

    assert rejected.returncode != 0
    assert "does not match the shared lab 75% fabric / 25% lbVip layout" in rejected.stderr


def test_client_gateway_uses_the_saved_subnet_ipam_plan(tmp_path: Path) -> None:
    helper = function_block("assert_client_gateway", "assert_same_subnet_l2")
    capture = tmp_path / "gateway-ping.txt"
    subnet = {"ipam": {"gateway_ipv4": "10.250.0.1"}}
    script = f"""
set -euo pipefail
CAPTURE={shlex.quote(str(capture))}
client_container() {{ printf 'container-%s' "$1"; }}
docker() {{ printf '%s\\n' "$*" >"$CAPTURE"; }}
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
{helper}
assert_client_gateway a1 {shlex.quote(json.dumps(subnet))}
"""

    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert capture.read_text().strip() == "exec container-a1 ping -n -c 3 -W 2 10.250.0.1"


def test_repeated_dhcp_lease_queries_use_distinct_private_result_files(tmp_path: Path) -> None:
    helper = function_block("discover_client_dhcp_lease", "offboard_client_from_subnet")
    (tmp_path / "client-a1.mac").write_text("02:00:00:00:00:01\n")
    (tmp_path / "client-a1.lease.json").write_text('{"address":"10.0.0.2"}\n')
    capture = tmp_path / "result-paths.txt"
    script = f"""
set -euo pipefail
TEMP_DIR={shlex.quote(str(tmp_path))}
AAP_JOB_RESULT_SEQUENCE=0
CAPTURE={shlex.quote(str(capture))}
declare -A CLIENT_ATTACHMENT_SUBNET=([a1]=11234567-89ab-cdef-0123-456789abcdef)
declare -A CLIENT_ATTACHMENT_ACTIVE=([a1]=true)
write_client_network_attachment_extra_vars() {{ :; }}
assert_network_attachment_state() {{ :; }}
run_agentless_net_aap_job() {{
    [[ "$1" == query_dhcp_lease ]]
    printf '%s\n' "$3" >>"$CAPTURE"
    printf '%s\n' '{{"artifacts":{{"osac_result":{{"dhcp_lease":{{"ip_address":"10.0.0.2","mac_address":"02:00:00:00:00:01"}}}}}}}}' >"$3"
}}
info() {{ :; }}
die() {{ printf 'ERROR: %s\n' "$*" >&2; exit 1; }}
{helper}
discover_client_dhcp_lease a1
discover_client_dhcp_lease a1
[[ "$(wc -l <"$CAPTURE")" -eq 2 ]]
result_one="$(sed -n '1p' "$CAPTURE")"
result_two="$(sed -n '2p' "$CAPTURE")"
[[ "$result_one" != "$result_two" ]]
[[ -s "$result_one" && -s "$result_two" ]]
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr


def test_network_attachment_vars_use_stored_subnet_snapshots(tmp_path: Path) -> None:
    helper = function_block("write_client_network_attachment_extra_vars", "attach_client_to_subnet")
    variables = tmp_path / "client-vars"
    subnet_id = "11234567-89ab-cdef-0123-456789abcdef"
    target_id = "01234567-89ab-cdef-0123-456789abcdef"
    attachment_uid = "21234567-89ab-cdef-0123-456789abcdef"
    subnet_input = {
        "resource": {
            "apiVersion": "osac.openshift.io/v1alpha1",
            "kind": "Subnet",
            "id": subnet_id,
            "metadata": {"name": "subnet-test", "namespace": "agentless-lab", "uid": "31234567-89ab-cdef-0123-456789abcdef", "generation": 1},
            "spec": {"ipv4Cidr": "10.0.0.0/28"},
        },
        "tenant": "agentless-lab",
        "virtual_network": {
            "apiVersion": "osac.openshift.io/v1alpha1",
            "kind": "VirtualNetwork",
            "id": "41234567-89ab-cdef-0123-456789abcdef",
            "metadata": {"name": "vn-test", "namespace": "agentless-lab", "uid": "51234567-89ab-cdef-0123-456789abcdef", "generation": 1},
            "spec": {"ipv4Cidr": "10.0.0.0/16"},
        },
        "ipam": {"gateway_ipv4": "10.0.0.1", "overlay_ipv4_cidrs": [], "physical_ipv4_cidrs": ["10.0.0.0/28"], "lb_vip_ipv4_cidrs": []},
    }
    subnet_cr = {"status": {"taskInput": subnet_input}}
    script = f"""
set -euo pipefail
TEMP_DIR={shlex.quote(str(tmp_path))}
OSAC_NAMESPACE=agentless-lab
declare -A CLIENT_BMI_API_ID=([a1]={target_id})
declare -A CLIENT_ATTACHMENT_UID=([a1]={attachment_uid})
declare -A CLIENT_PRESERVED_MAC=([a1]=02:00:00:00:00:01)
SUBNET_CR_JSON={shlex.quote(json.dumps(subnet_cr))}
subnet_cr_json() {{ printf '%s' "$SUBNET_CR_JSON"; }}
{helper}
write_client_network_attachment_extra_vars a1 {subnet_id} apply_network_attachment {shlex.quote(str(variables / 'apply-network-attachment.json'))}
write_client_network_attachment_extra_vars a1 {subnet_id} query_dhcp_lease {shlex.quote(str(variables / 'query-dhcp-lease.json'))}
write_client_network_attachment_extra_vars a1 {subnet_id} delete_network_attachment {shlex.quote(str(variables / 'delete-network-attachment.json'))}
for path in {shlex.quote(str(variables / 'apply-network-attachment.json'))} {shlex.quote(str(variables / 'query-dhcp-lease.json'))} {shlex.quote(str(variables / 'delete-network-attachment.json'))}; do
  jq -e --arg task "$(basename "$path" .json | tr '-' '_')"     --arg target {target_id} --arg na_uid {attachment_uid} --arg subnet {subnet_id} '
      .osac_job_vars.task == $task
      and .osac_job_vars.manager == {{"name":"agentless_net","type":"fabric","ansible_role":"osac.templates.agentless_net"}}
      and .osac_job_vars.resource.kind == "NetworkAttachment"
      and .osac_job_vars.resource.id == $target
      and .osac_job_vars.resource.metadata.uid == $na_uid
      and .osac_job_vars.target.id == $target
      and .osac_job_vars.target.host_name == "osac-e2e-a1"
      and .osac_job_vars.network_attachment.subnet == $subnet
      and .osac_job_vars.network_attachment.interface == {{"type":"physical","name":"eth0","mac_address":"02:00:00:00:00:01"}}
      and .osac_job_vars.subnet.id == $subnet
      and .osac_job_vars.virtual_network.id == "41234567-89ab-cdef-0123-456789abcdef"
      and .osac_job_vars.ipam.physical_ipv4_cidrs == ["10.0.0.0/28"]
      and (.osac_job_vars | has("network_attachment_macs") | not)
    ' "$path" >/dev/null
done
"""
    variables.mkdir()
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    for name in ("apply-network-attachment.json", "query-dhcp-lease.json", "delete-network-attachment.json"):
        assert (variables / name).stat().st_mode & 0o777 == 0o600


def test_client_attachment_is_idempotent_and_offboard_reuses_api_id(tmp_path: Path) -> None:
    helpers = (
        function_block("attach_client_to_subnet", "discover_client_dhcp_lease")
        + "\n"
        + function_block("offboard_client_from_subnet", "write_agentless_e2e_helpers")
    )
    subnet_id = "11234567-89ab-cdef-0123-456789abcdef"
    (tmp_path / "client-a1.mac").write_text("02:00:00:00:00:01\n")
    script = f"""
set -euo pipefail
TEMP_DIR={shlex.quote(str(tmp_path))}
AAP_JOB_RESULT_SEQUENCE=0
OSAC_NAMESPACE=agentless-lab
OSAC_TENANT=agentless-lab
declare -A CLIENT_ATTACHMENT_ACTIVE=()
declare -A CLIENT_ATTACHMENT_PENDING=()
declare -A CLIENT_ATTACHMENT_SUBNET=()
declare -A CLIENT_BMI_API_ID=()
declare -A CLIENT_ATTACHMENT_UID=()
declare -A CLIENT_PRESERVED_MAC=()
JOB_CALLS=0
write_client_network_attachment_extra_vars() {{
  local client="$1" subnet="$2" task="$3" output="$4"
  jq -n --arg task "$task" --arg subnet "$subnet" --arg id "${{CLIENT_BMI_API_ID[$client]}}" \
    '{{osac_job_vars:{{task:$task,resource:{{id:$id}},network_attachment:{{subnet:$subnet}}}}}}' >"$output"
}}
assert_network_attachment_state_absent() {{ :; }}
run_agentless_net_aap_job() {{
  local task="$1" vars="$2" output="$3"
  jq -e --arg task "$task" '.osac_job_vars.task == $task' "$vars" >/dev/null
  JOB_CALLS=$((JOB_CALLS + 1))
  cp "$vars" "$TEMP_DIR/job-$JOB_CALLS.json"
  printf '%s\n' "$output" >>"$TEMP_DIR/result-paths.txt"
  printf '{{"job_id":%d,"status":"successful","artifacts":{{}}}}\n' "$JOB_CALLS" >"$output"
}}
info() {{ :; }}
die() {{ printf 'ERROR: %s\n' "$*" >&2; exit 1; }}
{helpers}
attach_client_to_subnet a1 {subnet_id}
first_id="${{CLIENT_BMI_API_ID[a1]}}"
attach_client_to_subnet a1 {subnet_id}
[[ "$JOB_CALLS" == 1 && "${{CLIENT_ATTACHMENT_ACTIVE[a1]}}" == true ]]
[[ "${{CLIENT_ATTACHMENT_PENDING[a1]}}" == false ]]
offboard_client_from_subnet a1
[[ "$JOB_CALLS" == 2 && "${{CLIENT_ATTACHMENT_ACTIVE[a1]}}" == false ]]
[[ -z "${{CLIENT_BMI_API_ID[a1]:-}}" && -z "${{CLIENT_ATTACHMENT_SUBNET[a1]:-}}" ]]
attach_client_to_subnet a1 {subnet_id}
[[ "$JOB_CALLS" == 3 && "${{CLIENT_ATTACHMENT_ACTIVE[a1]}}" == true ]]
[[ "${{CLIENT_BMI_API_ID[a1]}}" != "$first_id" ]]
[[ "$(sort -u "$TEMP_DIR/result-paths.txt" | wc -l)" == 3 ]]
jq -e '.osac_job_vars.task == "delete_network_attachment"' "$TEMP_DIR/job-2.json" >/dev/null
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr


def test_client_cleanup_keeps_links_and_resources_when_offboarding_fails(tmp_path):
    helper = function_block("cleanup_dhcp_clients_and_attachments", "write_client_lease_expectations")
    events = tmp_path / "cleanup.log"
    script = f"""
set -euo pipefail
TEMP_DIR={shlex.quote(str(tmp_path))}
EVENTS={shlex.quote(str(events))}
declare -a DHCP_CLIENT_CONTAINERS=(test-run-a1)
declare -a DHCP_CLIENT_HOST_LINKS=(m12345678-a1)
declare -A CLIENT_ATTACHMENT_ACTIVE=([a1]=true)
declare -A CLIENT_ATTACHMENT_PENDING=([a1]=false)
client_container() {{ printf 'test-run-%s' "$1"; }}
stop_dhcp_client() {{ printf 'stop %s\\n' "$1" >>"$EVENTS"; }}
offboard_client_from_subnet() {{ return 1; }}
docker() {{
    printf 'docker %s\\n' "$*" >>"$EVENTS"
    case "$1 $2" in
        'inspect test-run-a1'|'exec test-run-a1') return 0 ;;
        *) return 2 ;;
    esac
}}
sudo() {{ printf 'sudo %s\\n' "$*" >>"$EVENTS"; return 0; }}
{helper}
if cleanup_dhcp_clients_and_attachments; then exit 1; fi
! grep -Fq 'docker rm -f test-run-a1' "$EVENTS"
! grep -Fq 'sudo ip link delete dev m12345678-a1' "$EVENTS"
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr


def test_dhcp_client_creation_restores_saved_mac_before_moving_macvlan(tmp_path):
    helper = function_block("create_dhcp_client_container", "create_dhcp_client_containers")
    events = tmp_path / "events.log"
    hook = tmp_path / "udhcpc-hook.sh"
    hook.write_text("#!/bin/sh\n")
    script = f"""
set -euo pipefail
TEMP_DIR={shlex.quote(str(tmp_path))}
DHCP_CLIENT_PREFIX=test-run
CLIENT_IMAGE=busybox:1.36.1
CLIENT_HOST_PARENT=leaf2-swp3
DHCP_CLIENT_HOOK={shlex.quote(str(hook))}
EVENTS={shlex.quote(str(events))}
declare -a DHCP_CLIENT_CONTAINERS=()
declare -a DHCP_CLIENT_HOST_LINKS=()
declare -A CLIENT_PRESERVED_MAC=([b1]=02:00:00:00:00:01)
client_link() {{ CLIENT_HOST_PARENT=leaf2-swp3; }}
client_container() {{ printf 'test-run-%s' "$1"; }}
client_macvlan_name() {{ printf 'm12345678-%s' "$1"; }}
info() {{ :; }}
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
sudo() {{
    [[ "$1" == ip && "$2" == link ]]
    printf 'sudo %s\\n' "$*" >>"$EVENTS"
}}
docker() {{
    case "$1 $2" in
        'run -d') printf 'container-id\\n' ;;
        'inspect -f') printf '1234\\n' ;;
        'exec test-run-b1')
            shift 2
            if [[ "$1" == cat ]]; then
                printf '02:00:00:00:00:01\\n'
            fi
            printf 'docker exec %s\\n' "$*" >>"$EVENTS"
            ;;
        cp*) printf 'docker cp\\n' >>"$EVENTS" ;;
        *) return 2 ;;
    esac
}}
{helper}
create_dhcp_client_container b1
[[ "$(<"$TEMP_DIR/client-b1.mac")" == 02:00:00:00:00:01 ]]
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    operations = events.read_text().splitlines()
    set_mac = next(i for i, event in enumerate(operations) if "address 02:00:00:00:00:01" in event)
    move_netns = next(i for i, event in enumerate(operations) if "netns 1234" in event)
    assert set_mac < move_netns


def test_runtime_source_pins_the_implementation_commit_and_requires_it_as_ancestor(tmp_path: Path) -> None:
    repository = tmp_path / "repository"
    repository.mkdir()

    def git(*arguments: str) -> str:
        result = subprocess.run(
            ["git", "-C", str(repository), *arguments],
            check=True,
            capture_output=True,
            text=True,
        )
        return result.stdout.strip()

    git("init", "--initial-branch=main")
    git("config", "user.name", "E2E Test")
    git("config", "user.email", "e2e@example.invalid")
    production_file = repository / "osac-aap" / "source.py"
    production_file.parent.mkdir()
    production_file.write_text("fix source\n")
    git("add", "osac-aap/source.py")
    git("commit", "-m", "base")
    git("checkout", "-b", "osac-6752-agentless-contract")
    production_file.write_text("implementation source\n")
    git("commit", "-am", "implementation")
    implementation_commit = git("rev-parse", "HEAD")
    git("checkout", "-b", "e2e")
    (repository / "vlan-e2e-agentless.sh").write_text("runner update\n")
    git("add", "vlan-e2e-agentless.sh")
    git("commit", "-m", "runner")

    helper_start = SOURCE.index("resolve_runtime_source() {")
    helper_end = SOURCE.index("\n}\n", helper_start) + 3
    helper = SOURCE[helper_start:helper_end]
    script = f"""
set -euo pipefail
{helper}
resolve_runtime_source {shlex.quote(str(repository))} osac-6752-agentless-contract
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ["osac-6752-agentless-contract", implementation_commit]
    assert git("merge-base", "osac-6752-agentless-contract", "HEAD") == implementation_commit
    assert subprocess.run(
        ["git", "-C", str(repository), "diff", "--quiet", "osac-6752-agentless-contract", "HEAD", "--", "osac-aap"]
    ).returncode == 0

    git("checkout", "osac-6752-agentless-contract")
    production_file.write_text("implementation advanced\n")
    git("commit", "-am", "advance implementation")
    git("checkout", "e2e")
    assert subprocess.run(
        ["git", "-C", str(repository), "diff", "--quiet", "osac-6752-agentless-contract", "HEAD", "--", "osac-aap"]
    ).returncode == 1
    advanced = run_bash(tmp_path, script)
    assert advanced.returncode != 0


def test_runtime_source_check_allows_only_declared_lab_overlays(tmp_path: Path) -> None:
    repository = tmp_path / "repository"
    installer = repository / "osac-installer"
    overlay = installer / "values" / "agentless-net-stub.yaml"
    chart_source = installer / "charts" / "osac" / "templates" / "deployment.yaml"
    infra_role = installer / "charts" / "osac-infra" / "templates" / "keycloak" / "resources.yaml"
    infra_test = installer / "scripts" / "test-service-account-idp-render.py"
    overlay.parent.mkdir(parents=True)
    chart_source.parent.mkdir(parents=True)
    infra_role.parent.mkdir(parents=True)
    infra_test.parent.mkdir(parents=True)
    overlay.write_text("base overlay\n")
    chart_source.write_text("base chart\n")
    infra_role.write_text("base infra role\n")
    infra_test.write_text("base infra test\n")

    def git(*arguments: str) -> str:
        result = subprocess.run(
            ["git", "-C", str(repository), *arguments],
            check=True,
            capture_output=True,
            text=True,
        )
        return result.stdout.strip()

    git("init", "--initial-branch=main")
    git("config", "user.name", "E2E Test")
    git("config", "user.email", "e2e@example.invalid")
    git("add", "osac-installer")
    git("commit", "-m", "base")
    git("checkout", "-b", "osac-6752-agentless-contract")
    chart_source.write_text("implementation chart\n")
    git("commit", "-am", "implementation")
    source_commit = git("rev-parse", "HEAD")
    git("checkout", "-b", "e2e")
    overlay.write_text("lab-specific overlay\n")
    infra_role.write_text("lab Keycloak role fix\n")
    infra_test.write_text("lab infra assertion\n")

    helper_start = SOURCE.index("assert_runtime_source_clean() {")
    helper_end = SOURCE.index("\n}\n", helper_start) + 3
    helper = SOURCE[helper_start:helper_end]
    command = (
        f"set -euo pipefail\n{helper}\n"
        f"assert_runtime_source_clean {shlex.quote(str(repository))} "
        f"{shlex.quote(source_commit)} osac-installer\n"
    )
    disallowed_without_infra_reuse = run_bash(tmp_path, command)
    assert disallowed_without_infra_reuse.returncode != 0
    assert "uncommitted changes" in disallowed_without_infra_reuse.stderr

    allowed_reuse_overlays = run_bash(tmp_path, f"VLAN_E2E_REUSE_INFRA=true\n{command}")
    assert allowed_reuse_overlays.returncode == 0, allowed_reuse_overlays.stderr

    chart_source.write_text("uncommitted chart change\n")
    changed_chart = run_bash(tmp_path, f"VLAN_E2E_REUSE_INFRA=true\n{command}")
    assert changed_chart.returncode != 0
    assert "uncommitted changes" in changed_chart.stderr


def test_runtime_source_rejects_a_missing_implementation_branch(tmp_path: Path) -> None:
    repository = tmp_path / "repository"
    repository.mkdir()
    subprocess.run(["git", "-C", str(repository), "init", "--initial-branch=main"], check=True)
    subprocess.run(["git", "-C", str(repository), "config", "user.name", "E2E Test"], check=True)
    subprocess.run(["git", "-C", str(repository), "config", "user.email", "e2e@example.invalid"], check=True)
    source = repository / "osac-aap" / "source.py"
    source.parent.mkdir()
    source.write_text("base\n")
    subprocess.run(["git", "-C", str(repository), "add", "osac-aap/source.py"], check=True)
    subprocess.run(["git", "-C", str(repository), "commit", "-m", "base"], check=True)

    helper_start = SOURCE.index("resolve_runtime_source() {")
    helper_end = SOURCE.index("\n}\n", helper_start) + 3
    helper = SOURCE[helper_start:helper_end]
    result = run_bash(
        tmp_path,
        f"set -euo pipefail\n{helper}\n"
        f"resolve_runtime_source {shlex.quote(str(repository))} "
        "osac-6752-agentless-contract\n",
    )
    assert result.returncode != 0


def test_runner_stages_are_ordered_and_source_revision_is_pinned():
    stage_markers = [
        'step "STEP 1 OF 5:',
        'step "STEP 2 OF 5:',
        'step "STEP 3 OF 5:',
        'step "STEP 4 OF 5:',
        'step "STEP 5 OF 5:',
    ]
    positions = [SOURCE.index(marker) for marker in stage_markers]

    assert positions == sorted(positions)
    assert 'IMAGE_SOURCE_COMMIT="$RUNTIME_SOURCE_COMMIT"' in SOURCE
    assert 'IMPLEMENTATION_BRANCH_NAME="${VLAN_E2E_RUNTIME_BRANCH:-e2e}"' in SOURCE
    assert 'OSAC_PROFILE="${OSAC_PROFILE:-agentless-lab}"' in SOURCE


def test_agentless_jobs_pin_the_aap_project_revision():
    assert '--project-revision "$AAP_PROJECT_EXPECTED_REVISION"' in SOURCE
    assert '--project-revision "$RUNTIME_SOURCE_COMMIT"' not in SOURCE


def test_aap_project_follows_upstream_unless_the_branch_changes_aap():
    assert 'AAP_UPSTREAM_GIT_URI="${AAP_UPSTREAM_GIT_URI:-https://github.com/osac-project/osac}"' in SOURCE
    assert 'AAP_FORK_GIT_URI="${AAP_FORK_GIT_URI:-https://github.com/ybettan/osac}"' in SOURCE
    assert (
        'if aap_source_differs_from "$REPO_ROOT" "$AAP_MAIN_BASE_COMMIT" '
        '"$RUNTIME_SOURCE_COMMIT"; then' in SOURCE
    )
    assert 'AAP_PROJECT_GIT_BRANCH="${AAP_PROJECT_GIT_BRANCH:-${AAP_MAIN_BASE_COMMIT}}"' in SOURCE
    assert (
        'AAP_PROJECT_EXPECTED_REVISION="${AAP_PROJECT_EXPECTED_REVISION:-${AAP_MAIN_BASE_COMMIT}}"'
        in SOURCE
    )
    assert 'AAP_PROJECT_GIT_BRANCH="${AAP_PROJECT_GIT_BRANCH:-${RUNTIME_SOURCE_BRANCH}}"' in SOURCE
    assert (
        'AAP_PROJECT_EXPECTED_REVISION="${AAP_PROJECT_EXPECTED_REVISION:-${RUNTIME_SOURCE_COMMIT}}"'
        in SOURCE
    )
    assert (
        "AAP_PROJECT_GIT_URI points at the upstream project but osac-aap differs" in SOURCE
    )


def test_runner_accepts_caller_provided_images():
    for image_name in ("AAP_IMAGE", "OPERATOR_IMAGE", "FULFILLMENT_IMAGE", "BMF_IMAGE"):
        assert f'{image_name}_OVERRIDE="${{{image_name}:-}}"' in SOURCE
    assert '[[ -n "${!override_name}" ]] && continue' in SOURCE
    assert (
        "Caller-provided ${runtime_image_name} is unavailable locally and could not be pulled"
        in SOURCE
    )


def test_runner_verifies_reused_images_are_pullable():
    assert 'VLAN_E2E_VERIFY_IMAGE_PULL="${VLAN_E2E_VERIFY_IMAGE_PULL:-true}"' in SOURCE
    assert 'VLAN_E2E_VERIFY_IMAGE_PULL must be true or false' in SOURCE
    assert '"$CONTAINER_TOOL" pull -q "$runtime_image"' in SOURCE
    assert "is not pullable from its registry" in SOURCE


def test_aap_source_differs_only_when_osac_aap_changes(tmp_path: Path) -> None:
    repository = tmp_path / "repository"
    repository.mkdir()
    subprocess.run(["git", "-C", str(repository), "init", "--initial-branch=main"], check=True)
    subprocess.run(["git", "-C", str(repository), "config", "user.name", "E2E Test"], check=True)
    subprocess.run(["git", "-C", str(repository), "config", "user.email", "e2e@example.invalid"], check=True)
    source = repository / "osac-aap" / "source.py"
    source.parent.mkdir()
    source.write_text("base\n")
    subprocess.run(["git", "-C", str(repository), "add", "osac-aap/source.py"], check=True)
    subprocess.run(["git", "-C", str(repository), "commit", "-m", "base"], check=True)
    base_commit = subprocess.run(
        ["git", "-C", str(repository), "rev-parse", "HEAD"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()

    other = repository / "docs" / "note.md"
    other.parent.mkdir()
    other.write_text("runner only\n")
    subprocess.run(["git", "-C", str(repository), "add", "docs/note.md"], check=True)
    subprocess.run(["git", "-C", str(repository), "commit", "-m", "docs"], check=True)
    docs_commit = subprocess.run(
        ["git", "-C", str(repository), "rev-parse", "HEAD"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()

    source.write_text("changed\n")
    subprocess.run(["git", "-C", str(repository), "add", "osac-aap/source.py"], check=True)
    subprocess.run(["git", "-C", str(repository), "commit", "-m", "aap"], check=True)
    aap_commit = subprocess.run(
        ["git", "-C", str(repository), "rev-parse", "HEAD"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()

    helper_start = INFRA_SOURCE.index("aap_source_differs_from() {")
    helper_end = INFRA_SOURCE.index("\n}\n", helper_start) + 3
    helper = INFRA_SOURCE[helper_start:helper_end]
    script = f"""
set -euo pipefail
{helper}
for candidate in {base_commit} {docs_commit} {aap_commit}; do
    if aap_source_differs_from {shlex.quote(str(repository))} {base_commit} "$candidate"; then
        printf '%s differs\\n' "$candidate"
    else
        printf '%s same\\n' "$candidate"
    fi
done
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == [
        f"{base_commit} same",
        f"{docs_commit} same",
        f"{aap_commit} differs",
    ]


def test_aap_main_base_is_resolved_by_upstream_remote_url(tmp_path: Path) -> None:
    repository = tmp_path / "repository"
    repository.mkdir()
    subprocess.run(["git", "-C", str(repository), "init", "--initial-branch=main"], check=True)
    subprocess.run(["git", "-C", str(repository), "config", "user.name", "E2E Test"], check=True)
    subprocess.run(["git", "-C", str(repository), "config", "user.email", "e2e@example.invalid"], check=True)
    readme = repository / "README.md"
    readme.write_text("base\n")
    subprocess.run(["git", "-C", str(repository), "add", "README.md"], check=True)
    subprocess.run(["git", "-C", str(repository), "commit", "-m", "base"], check=True)
    base_commit = subprocess.run(
        ["git", "-C", str(repository), "rev-parse", "HEAD"],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.strip()
    subprocess.run(
        [
            "git",
            "-C",
            str(repository),
            "remote",
            "add",
            "upstream",
            "git@github.com:osac-project/osac.git",
        ],
        check=True,
    )
    subprocess.run(
        ["git", "-C", str(repository), "update-ref", "refs/remotes/upstream/main", base_commit],
        check=True,
    )
    readme.write_text("fork main moved\n")
    subprocess.run(["git", "-C", str(repository), "commit", "-am", "fork main"], check=True)

    helper_start = INFRA_SOURCE.index("normalize_git_uri() {")
    helper_end = INFRA_SOURCE.index("\n}\n", INFRA_SOURCE.index("resolve_aap_main_base() {")) + 3
    helper = INFRA_SOURCE[helper_start:helper_end]
    script = f"""
set -euo pipefail
AAP_UPSTREAM_GIT_URI=https://github.com/osac-project/osac
{helper}
resolve_aap_main_base {shlex.quote(str(repository))}
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == base_commit


def test_git_uri_normalization_matches_https_and_ssh_forms(tmp_path: Path) -> None:
    helper_start = INFRA_SOURCE.index("normalize_git_uri() {")
    helper_end = INFRA_SOURCE.index("\n}\n", helper_start) + 3
    helper = INFRA_SOURCE[helper_start:helper_end]
    script = f"""
set -euo pipefail
{helper}
normalize_git_uri https://github.com/osac-project/osac.git
normalize_git_uri git@github.com:osac-project/osac.git
normalize_git_uri ssh://git@github.com/osac-project/osac
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ["github.com/osac-project/osac"] * 3


def test_bmaas_activates_ironic_before_osac_install_preflight() -> None:
    api_ready = SOURCE.index('oc wait nodes --all --for=condition=Ready')
    bmaas_activation = SOURCE.index("\nbmaas_activate_ironic\n", api_ready)
    osac_install = SOURCE.index('step "STEP 2 OF 5:', bmaas_activation)
    activation_helper = INFRA_SOURCE[
        INFRA_SOURCE.index("\nbmaas_activate_ironic() {") : INFRA_SOURCE.index(
            "\nbmaas_wire_host_link_to_switch_guest() {"
        )
    ]

    assert api_ready < bmaas_activation < osac_install
    assert "kind: Provisioning" in activation_helper
    assert 'provisioningNetwork: "Disabled"' in activation_helper
    assert "disableVirtualMediaTLS: true" in activation_helper
    assert "watchAllNamespaces: true" in activation_helper
    assert "for ((attempt = 1; attempt <= 60; attempt++))" in activation_helper
    assert 'oc wait --for=condition=Ready pods' in activation_helper
    assert "baremetal-operator-webhook-service" in activation_helper


def test_bmaas_upgrade_syncs_aap_before_template_publication() -> None:
    setup_start = SOURCE.index('if [[ -n "$EXISTING_OSAC_RELEASE" \\\n')
    setup_end = SOURCE.index('if [[ "$OSAC_DEPLOYMENT_NEEDED" == false ]]', setup_start)
    aap_sync = SOURCE[setup_start:setup_end]
    upgrade = SOURCE.index('helm upgrade osac "${INSTALLER_DIR}/charts/osac"', setup_end)

    assert '"$OSAC_DEPLOYMENT_NEEDED" == true' in aap_sync
    assert aap_sync.index("prepare_aap_ca_bundle") < aap_sync.index("sync_aap_project_revision")
    assert aap_sync.index("sync_aap_project_revision") < aap_sync.index("configure_aap_execution_environment")
    assert aap_sync.index("configure_aap_execution_environment") < upgrade


def test_bmaas_host_setup_uses_valid_bridge_names_and_single_nic_fixture() -> None:
    prepare_start = INFRA_SOURCE.index("\nbmaas_prepare_hosts() {")
    prepare_end = INFRA_SOURCE.index("\nbmaas_provisioning_vlan_id() {", prepare_start)
    prepare = INFRA_SOURCE[prepare_start:prepare_end]
    register_start = INFRA_SOURCE.index("\nbmaas_register_prepared_host() {")
    register_end = INFRA_SOURCE.index("\nassert_fabric_isolation() {", register_start)
    register = INFRA_SOURCE[register_start:register_end]
    create_start = INFRA_SOURCE.index("\nbmaas_create_virtual_bmh() {")
    create_end = INFRA_SOURCE.index("\n# Normalize a carried-over virtual BMH", create_start)
    create = INFRA_SOURCE[create_start:create_end]

    assert 'bridge="br-bmaas-l1"' in prepare
    assert 'bridge="br-bmaas-l2"' not in prepare
    assert "osac-test-infra" not in prepare
    assert "setup-virtual-bmh.sh" not in prepare
    assert 'ip -d link show "$host_link"' in prepare
    assert '"link-netns ${switch}"' in prepare
    assert 'sudo ip link del "$host_link"' in prepare
    assert "bmaas_create_virtual_bmh" in prepare
    assert "bmaas_normalize_host_nic" in prepare
    assert "ensure_bmaas_bmh_bmc" not in prepare
    assert "virsh attach-interface" not in prepare
    assert 'ensure_bmaas_sushy_emulator' in register
    assert register.index("bmaas_assert_provisioning_path") < register.index(
        "ensure_bmaas_sushy_emulator"
    )
    assert register.index("ensure_bmaas_sushy_emulator") < register.index(
        'virsh start "$bmh_name"'
    )
    assert register.index('virsh start "$bmh_name"') < register.index(
        "inspect.metal3.io="
    )
    assert register.index("ensure_bmaas_sushy_emulator") < register.index(
        "ensure_bmaas_bmh_bmc"
    )
    assert register.index('ensure_bmaas_bmh_bmc "$bmh_name" "$bmh_namespace"') < register.index(
        "inspect.metal3.io="
    )
    assert "interface type='bridge'" in create
    assert create.count("<interface type=") == 1
    assert "<source bridge='${bridge}'/>" in create
    assert "osac-test-infra" not in create
    assert "qemu-img create -f qcow2" in create
    assert "OVMF_CODE.secboot.fd" in create
    assert "<loader readonly='yes' secure='yes' type='pflash'>" in create
    assert "<nvram>${vars_path}</nvram>" in create


def test_bmaas_redfish_endpoint_uses_shared_fabric_address(tmp_path: Path) -> None:
    helpers = function_block("bmaas_redfish_bmc_address", "bmaas_sushy_healthy")
    existing_config = tmp_path / "sushy-emulator.conf"
    existing_config.write_text(
        'SUSHY_EMULATOR_LISTEN_IP = "192.168.162.1"\n'
        "SUSHY_EMULATOR_LISTEN_PORT = 8000\n"
        'SUSHY_EMULATOR_STORAGE_POOL = "bmh-agentless-lab-mgmt"\n'
    )
    existing_config.chmod(0o600)
    new_config = tmp_path / "new" / "sushy-emulator.conf"
    script = f"""
set -euo pipefail
HUB_HOST_ADDRESS=192.168.162.2
SUSHY_PORT=8000
MGMT_CLONE_NAME=agentless-lab-mgmt
{helpers}
bmaas_redfish_bmc_address 'redfish-virtualmedia+http://192.168.162.1:8000/redfish/v1/Systems/system-uuid'
bmaas_update_sushy_config {shlex.quote(str(existing_config))} 192.168.162.2 8000
bmaas_update_sushy_config {shlex.quote(str(existing_config))} 192.168.162.2 8000
bmaas_update_sushy_config {shlex.quote(str(new_config))} 192.168.162.2 8000
"""

    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == [
        "redfish-virtualmedia+http://192.168.162.2:8000/redfish/v1/Systems/system-uuid",
        "changed",
        "unchanged",
        "created",
    ]
    existing_text = existing_config.read_text()
    assert 'SUSHY_EMULATOR_LISTEN_IP = "192.168.162.2"' in existing_text
    assert "SUSHY_EMULATOR_LISTEN_PORT = 8000" in existing_text
    assert 'SUSHY_EMULATOR_STORAGE_POOL = "bmh-agentless-lab-mgmt"' in existing_text
    assert existing_config.stat().st_mode & 0o777 == 0o600
    new_text = new_config.read_text()
    assert 'SUSHY_EMULATOR_LISTEN_IP = "192.168.162.2"' in new_text
    assert 'SUSHY_EMULATOR_STORAGE_POOL = "bmh-agentless-lab-mgmt"' in new_text
    assert new_config.stat().st_mode & 0o777 == 0o600


def test_bmaas_sushy_emulator_rebinds_to_fabric_endpoint(tmp_path: Path) -> None:
    helpers = function_block("bmaas_update_sushy_config", "ensure_bmaas_bmh_bmc")
    home_dir = tmp_path / "home"
    config_dir = home_dir / "sushy-test-lab"
    config_dir.mkdir(parents=True, mode=0o700)
    config_file = config_dir / "sushy-emulator.conf"
    config_file.write_text(
        'SUSHY_EMULATOR_LISTEN_IP = "192.168.162.1"\n'
        "SUSHY_EMULATOR_LISTEN_PORT = 8000\n"
        'SUSHY_EMULATOR_STORAGE_POOL = "bmh-test-lab"\n'
    )
    config_file.chmod(0o600)
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    fake_ip = bin_dir / "ip"
    fake_ip.write_text(
        """#!/bin/sh
printf '%s\\n' "2: br-test    inet 192.0.2.2/24 scope global br-test"
"""
    )
    fake_ip.chmod(0o755)
    fake_curl = bin_dir / "curl"
    fake_curl.write_text(
        """#!/bin/sh
printf '%s\\n' "$*" >>"$FAKE_CURL_LOG"
exit 0
"""
    )
    fake_curl.chmod(0o755)
    fake_sushy = bin_dir / "sushy-emulator"
    fake_sushy.write_text(
        """#!/bin/sh
printf '%s\\n' "$*" >>"$FAKE_SUSHY_LOG"
trap 'exit 0' TERM INT
while :; do sleep 0.2; done
"""
    )
    fake_sushy.chmod(0o755)
    script = f"""
set -euo pipefail
HOME={shlex.quote(str(home_dir))}
MGMT_CLONE_NAME=test-lab
FABRIC_BRIDGE=br-test
HUB_HOST_ADDRESS=192.0.2.2
SUSHY_PORT=8000
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ :; }}
pid_file={shlex.quote(str(config_dir / "sushy.pid"))}
cleanup() {{
    if [[ -f "$pid_file" ]]; then
        pid="$(cat "$pid_file" 2>/dev/null || true)"
        if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
            kill -TERM "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    fi
}}
trap cleanup EXIT
exec 9>{shlex.quote(str(tmp_path / "runner.lock"))}
flock -n 9
{helpers}
ensure_bmaas_sushy_emulator
grep -Fq 'SUSHY_EMULATOR_LISTEN_IP = "192.0.2.2"' {shlex.quote(str(config_file))}
first_pid="$(cat "$pid_file")"
kill -0 "$first_pid"
sed -i 's/192.0.2.2/192.0.2.9/' {shlex.quote(str(config_file))}
ensure_bmaas_sushy_emulator
second_pid="$(cat "$pid_file")"
[[ "$second_pid" != "$first_pid" ]]
if bmaas_process_running "$first_pid"; then
    printf 'old sushy process %s survived rebind\\n' "$first_pid" >&2
    exit 1
fi
grep -Fq 'SUSHY_EMULATOR_LISTEN_IP = "192.0.2.2"' {shlex.quote(str(config_file))}
exec 9>&-
exec 8>{shlex.quote(str(tmp_path / "runner.lock"))}
flock -n 8
exec 8>&-
"""

    result = run_bash(
        tmp_path,
        script,
        env={
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "FAKE_CURL_LOG": str(tmp_path / "curl.log"),
            "FAKE_SUSHY_LOG": str(tmp_path / "sushy.log"),
        },
    )

    assert result.returncode == 0, result.stderr
    assert (config_file.stat().st_mode & 0o777) == 0o600
    starts = (tmp_path / "sushy.log").read_text().splitlines()
    assert len(starts) == 2
    assert all(str(config_file) in line for line in starts)


def test_bmaas_bmh_bmc_update_restores_online_and_waits_for_healthy_host(
    tmp_path: Path,
) -> None:
    address_helper = function_block("bmaas_redfish_bmc_address", "bmaas_update_sushy_config")
    bmh_helper = function_block("ensure_bmaas_bmh_bmc", "bmaas_prepare_hosts")
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    oc_log = tmp_path / "oc.log"
    oc_state = tmp_path / "oc.state"
    fake_oc = bin_dir / "oc"
    fake_oc.write_text(
        """#!/bin/sh
count=0
if [ -f "$FAKE_OC_STATE" ]; then count=$(cat "$FAKE_OC_STATE"); fi
case "$*" in
  *"get bmh test-bmh -n host-inventory -o json"*)
    if [ "$count" -ge 3 ]; then
      printf '%s\\n' "$FAKE_BMH_READY"
    elif [ "$count" -ge 1 ]; then
      printf '%s\\n' "$FAKE_BMH_DETACHED"
    else
      printf '%s\\n' "$FAKE_BMH_INITIAL"
    fi
    ;;
  *"patch bmh test-bmh -n host-inventory"*)
    printf '%s\\n' "$*" >>"$FAKE_OC_LOG"
    count=$((count + 1))
    printf '%s\\n' "$count" >"$FAKE_OC_STATE"
    exit 0
    ;;
  *)
    exit 1
    ;;
esac
"""
    )
    fake_oc.chmod(0o755)
    new_address = "redfish-virtualmedia+http://192.168.162.2:8000/redfish/v1/Systems/system-uuid"
    bmh_initial = {
        "spec": {
            "online": False,
            "bmc": {
                "address": "redfish-virtualmedia+http://192.168.162.1:8000/redfish/v1/Systems/system-uuid"
            },
        },
        "status": {
            "operationalStatus": "error",
            "errorType": "registration error",
            "provisioning": {"state": "available"},
        },
    }
    bmh_detached = {
        "spec": bmh_initial["spec"],
        "status": {
            "operationalStatus": "detached",
            "errorType": "",
            "provisioning": {"state": "available"},
        },
    }
    bmh_ready = {
        "spec": {"online": True, "bmc": {"address": new_address}},
        "status": {
            "operationalStatus": "OK",
            "errorType": "",
            "provisioning": {"state": "available"},
        },
    }
    script = f"""
set -euo pipefail
HUB_HOST_ADDRESS=192.168.162.2
SUSHY_PORT=8000
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ printf 'INFO: %s\\n' "$*" >&2; }}
{address_helper}
{bmh_helper}
ensure_bmaas_bmh_bmc test-bmh host-inventory
"""

    result = run_bash(
        tmp_path,
        script,
        env={
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "FAKE_OC_LOG": str(oc_log),
            "FAKE_OC_STATE": str(oc_state),
            "FAKE_BMH_INITIAL": json.dumps(bmh_initial),
            "FAKE_BMH_DETACHED": json.dumps(bmh_detached),
            "FAKE_BMH_READY": json.dumps(bmh_ready),
        },
    )

    assert result.returncode == 0, result.stderr
    patches = [line for line in oc_log.read_text().splitlines() if line.startswith("patch bmh ")]
    assert len(patches) == 3
    assert '"baremetalhost.metal3.io/detached":""' in patches[0]
    assert new_address in patches[1]
    assert '"online":true' in patches[1]
    assert new_address in patches[2]
    assert '"online":true' in patches[2]
    assert '"baremetalhost.metal3.io/detached":null' in patches[2]
    assert "BareMetalHost test-bmh is reachable" in result.stderr


def test_bmaas_host_link_is_wired_into_the_boxen_switch_guest(tmp_path) -> None:
    log_path = tmp_path / "docker.log"
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    fake_docker = bin_dir / "docker"
    fake_docker.write_text(
        """#!/bin/sh
printf '%s\\n' "$*" >> "$FAKE_DOCKER_LOG"
case "$1" in
  inspect) exit 0 ;;
  exec)
    shift
    shift
    case "$*" in
      *cmdline*) printf '%s\\n' "$FAKE_QEMU_ARGS"; exit 0 ;;
      *pgrep*) exit "${FAKE_PGREP_STATUS:-0}" ;;
      *"ip link show"*) exit "${FAKE_TAP_STATUS:-0}" ;;
      *) exit 0 ;;
    esac ;;
esac
exit 0
"""
    )
    fake_docker.chmod(0o755)

    qemu_args = "\n".join(
        [
            "-device",
            "virtio-net-pci,netdev=p005,bus=pci.1,addr=0x6,mac=52:54:00:c5:49:05",
            "-netdev",
            "tap,id=p005,ifname=tap5,script=no,downscript=no",
            "-device",
            "virtio-net-pci,netdev=p006,bus=pci.1,addr=0x7,mac=52:54:00:9d:b4:06",
            "-netdev",
            "tap,id=p006,ifname=tap6,script=no,downscript=no",
        ]
    )
    result = run_bash(
        tmp_path,
        f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ printf 'INFO: %s\\n' "$*" >&2; }}
source {shlex.quote(str(BMAAS_RUNNER))}
bmaas_wire_host_link_to_switch_guest clab-agentless-net-lab-leaf-2 swp5
""",
        env={
            "VLAN_E2E_BMAAS_LIBRARY": "true",
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "FAKE_DOCKER_LOG": str(log_path),
            "FAKE_QEMU_ARGS": qemu_args,
        },
    )

    assert result.returncode == 0, result.stderr
    commands = log_path.read_text()
    # The guest tap is resolved from the QEMU device pair, not assumed.
    assert commands.count("bmaas-switch-port") == 1
    assert commands.rstrip().endswith("bmaas-switch-port swp5 tap5")
    # Both directions are redirected and the port is brought up first.
    assert 'wire "$port" "$tap"' in commands
    assert 'wire "$tap" "$port"' in commands
    assert "tc filter add dev" in commands
    assert "action mirred egress redirect" in commands


def test_bmaas_host_link_skips_a_container_switch_without_a_guest(tmp_path) -> None:
    log_path = tmp_path / "docker.log"
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    fake_docker = bin_dir / "docker"
    fake_docker.write_text(
        """#!/bin/sh
printf '%s\\n' "$*" >> "$FAKE_DOCKER_LOG"
if [ "$1" = exec ]; then exit "$FAKE_PGREP_STATUS"; fi
exit 0
"""
    )
    fake_docker.chmod(0o755)

    result = run_bash(
        tmp_path,
        f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ printf 'INFO: %s\\n' "$*" >&2; }}
source {shlex.quote(str(BMAAS_RUNNER))}
bmaas_wire_host_link_to_switch_guest clab-agentless-net-lab-leaf-2 swp5
""",
        env={
            "VLAN_E2E_BMAAS_LIBRARY": "true",
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "FAKE_DOCKER_LOG": str(log_path),
            "FAKE_PGREP_STATUS": "1",
        },
    )

    assert result.returncode == 0, result.stderr
    assert "bmaas-switch-port" not in log_path.read_text()
    assert "Wired the" not in result.stderr


def test_bmaas_host_link_refuses_an_unresolvable_guest_port(tmp_path) -> None:
    log_path = tmp_path / "docker.log"
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    fake_docker = bin_dir / "docker"
    fake_docker.write_text(
        """#!/bin/sh
printf '%s\\n' "$*" >> "$FAKE_DOCKER_LOG"
case "$1" in
  inspect) exit 0 ;;
  exec)
    shift
    shift
    case "$*" in
      *cmdline*) printf '%s\\n' "-netdev" "tap,id=p005,ifname=tap5"; exit 0 ;;
      *pgrep*) exit 0 ;;
      *) exit 0 ;;
    esac ;;
esac
exit 0
"""
    )
    fake_docker.chmod(0o755)

    result = run_bash(
        tmp_path,
        f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ printf 'INFO: %s\\n' "$*" >&2; }}
source {shlex.quote(str(BMAAS_RUNNER))}
bmaas_wire_host_link_to_switch_guest clab-agentless-net-lab-leaf-2 swp5
""",
        env={
            "VLAN_E2E_BMAAS_LIBRARY": "true",
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "FAKE_DOCKER_LOG": str(log_path),
        },
    )

    assert result.returncode != 0
    assert "refusing to wire a dead BMaaS link" in result.stderr


def test_bmaas_host_bridge_traffic_bypasses_the_host_forward_drop() -> None:
    prepare_start = INFRA_SOURCE.index("\nbmaas_prepare_hosts() {")
    prepare_end = INFRA_SOURCE.index("\nbmaas_provisioning_vlan_id() {", prepare_start)
    helper = INFRA_SOURCE[prepare_start:prepare_end]

    assert "net.bridge.bridge-nf-call-iptables" in helper
    assert "-m physdev --physdev-is-bridged" in helper
    assert "iptables -C FORWARD" in helper
    assert "iptables -I FORWARD 1" in helper
    assert "for direction in --physdev-in --physdev-out" in helper
    # The allow rules must exist before any virtual host NIC carries traffic.
    assert helper.index("iptables -I FORWARD 1") < helper.index("bmaas_create_virtual_bmh")
    assert helper.index("iptables -I FORWARD 1") < helper.index("bmaas_normalize_host_nic")


def test_bmaas_switch_ports_are_ready_before_host_inspection() -> None:
    up = INFRA_SOURCE[
        INFRA_SOURCE.index("\nvlan_infra_up() {") : INFRA_SOURCE.index(
            "\nvlan_infra_prepare_cleanup() {"
        )
    ]
    playbook = yaml.safe_load(
        (REPO_ROOT / "tests/e2e/agentless_net/lab/configure_bmaas_access_ports.yml").read_text()
    )
    task = playbook[0]["tasks"][0]

    assert up.index("bmaas_configure_host_ports") < up.index("bmaas_prepare_hosts")
    assert up.index("ensure_fabric_isolation") < up.index("bmaas_register_prepared_host")
    assert up.index("bmaas_register_prepared_host") < up.index("prepare_aap_networking_instance_group")
    assert "bmaas_activate_ironic" in up
    assert task["ansible.builtin.include_role"]["name"] == "ansible_network.network_runner.switch"
    assert task["ansible.builtin.include_role"]["tasks_from"] == "conf_access_port"
    assert task["vars"]["port_description"] == "OSAC BMaaS provisioning port"


def test_agentless_overlay_is_bmaas_only_with_physical_ipam_and_fresh_state() -> None:
    overlay = yaml.safe_load((REPO_ROOT / "osac-installer/values/agentless-net-stub.yaml").read_text())
    profile = yaml.safe_load((REPO_ROOT / "osac-installer/values/bmaas-ci/instance.yaml").read_text())

    networking = overlay["global"]["networking"]
    assert networking["provisioningEnabled"] is True
    assert networking["fabricManager"] == "agentless_net"
    assert networking["k8sManager"] == ""
    assert networking["networkClass"]["addressPlan"] == {"overlay": 0, "fabric": 1, "lbVip": 0}
    assert overlay["aap"]["instanceGroups"]["networkFulfillment"]["config"] == {
        "AGENTLESS_NET_STATE_FILE": "/etc/osac/agentless_network_state_osac_7971.sqlite3",
        "AGENTLESS_NET_EXTERNAL_INTERFACE": "eth2",
    }
    assert overlay["operator"]["tenants"] == [{"name": "shared"}]
    assert overlay["global"]["services"]["bmaas"]["enabled"] is True
    assert overlay["bmf"]["replicaCount"] == 1
    assert overlay["bmf"]["metal3"]["enabled"] is True
    assert overlay["bmf"]["metal3"]["namespace"] == "host-inventory"
    assert profile["global"]["services"] == {
        "caas": {"enabled": False},
        "vmaas": {"enabled": False},
        "bmaas": {"enabled": True},
        "maas": {"enabled": False},
    }


def test_bootstrap_pool_precedes_default_networking_and_keeps_existing_rows() -> None:
    setup_start = SOURCE.index('step "STEP 4 OF 5: Initializing provider and fabric"')
    setup_end = SOURCE.index('step "STEP 5 OF 5: Running', setup_start)
    setup = SOURCE[setup_start:setup_end]

    assert setup.index("ensure_bootstrap_external_ip_pool") < setup.index("ensure_osac_tenant")
    assert setup.index("ensure_osac_tenant") < setup.index("wait_for_tenant_default_networking")
    assert "BOOTSTRAP_EXTERNAL_IP_POOL_NAME" in SOURCE
    assert 'metadata.tenant == "shared"' in function_block("ensure_bootstrap_external_ip_pool", "external_ip_pool_rpc_error_is_not_found")
    assert "assert_baseline_state_unchanged" in SOURCE
    assert "assert_legacy_provider_state_unchanged" in SOURCE


def test_tenant_default_networking_wait_reads_private_tenant_status(tmp_path: Path) -> None:
    private_get = function_block("tenant_private_get", "wait_for_tenant_default_networking")
    waiter = function_block("wait_for_tenant_default_networking", "external_ip_pool_list_items")
    tenant = {
        "object": {
            "id": "agentless-lab",
            "status": {
                "state": "TENANT_STATE_SYNCED",
                "conditions": [
                    {
                        "type": "TENANT_CONDITION_TYPE_DEFAULT_NETWORKING_READY",
                        "status": "CONDITION_STATUS_TRUE",
                        "reason": "AllResourcesReady",
                        "message": "All default networking resources are ready",
                    }
                ],
            },
        }
    }
    script = f"""
set -euo pipefail
OSAC_TENANT=agentless-lab
tenant_private_get() {{ printf '%s\\n' "$TENANT_RESPONSE"; }}
info() {{ :; }}
die() {{ printf '%s\\n' "$1" >&2; exit 1; }}
{waiter}
wait_for_tenant_default_networking
"""
    result = run_bash(tmp_path, script, {"TENANT_RESPONSE": json.dumps(tenant)})

    assert result.returncode == 0, result.stderr
    assert "osac.private.v1.Tenants/Get" in private_get
    assert "--output json" not in waiter
    assert '.object.status.conditions[]?' in waiter


def test_networking_status_uses_conditions_and_task_jobs_without_resetting_history() -> None:
    assert ".status.phase" not in SOURCE
    assert ".status.provisioningJobs" not in SOURCE
    assert "--subresource=status" not in SOURCE
    assert 'select(.task == $task and .manager == $manager)' in SOURCE
    assert '.status.conditions[]? | select(.type == "Ready")' in SOURCE


def test_deployment_comparison_uses_only_supported_networkclass_values() -> None:
    settings = function_block("deployment_settings", "prepare_upgrade_values")
    expected_start = SOURCE.index("EXPECTED_DEPLOYMENT_SETTINGS=")
    expected_end = SOURCE.index("OSAC_DEPLOYMENT_NEEDED=", expected_start)
    expected = SOURCE[expected_start:expected_end]

    assert ".global.networking.networkClass.title" not in settings
    assert "networkClassTitle" not in expected
    assert "networkClass.addressPlan" in settings
    assert "addressPlan:{overlay:0,fabric:1,lbVip:0}" in expected


def test_deployment_uses_the_source_pinned_aap_image_for_bootstrap_and_jobs() -> None:
    settings = function_block("deployment_settings", "prepare_upgrade_values")
    expected_start = SOURCE.index("EXPECTED_DEPLOYMENT_SETTINGS=")
    expected_end = SOURCE.index("OSAC_DEPLOYMENT_NEEDED=", expected_start)
    expected = SOURCE[expected_start:expected_end]

    assert "bootstrapImage: .aap.bootstrap.image" in settings
    assert "--set-string aap.bootstrap.image=${AAP_IMAGE}" in SOURCE
    assert '--set-string "aap.bootstrap.image=${AAP_IMAGE}"' in SOURCE
    assert "bootstrapImage:$ee" in expected


def test_runner_can_adopt_osac_crds_for_a_fresh_namespace_reinstall() -> None:
    assert 'VLAN_E2E_TAKE_OWNERSHIP="${VLAN_E2E_TAKE_OWNERSHIP:-false}"' in SOURCE
    assert 'EXTRA_HELM_ARGS+=" --take-ownership"' in SOURCE
    assert 'INFRA_HELM_ARGS="--take-ownership"' in SOURCE
    assert '"INFRA_HELM_ARGS=${INFRA_HELM_ARGS}"' in SOURCE
    assert "VLAN_E2E_TAKE_OWNERSHIP must be true or false" in SOURCE


def test_runner_can_reinstall_osac_without_upgrading_healthy_infra() -> None:
    assert 'VLAN_E2E_REUSE_INFRA="${VLAN_E2E_REUSE_INFRA:-false}"' in SOURCE
    assert '[[ "$VLAN_E2E_REUSE_INFRA" == true ]]' in SOURCE
    assert "INSTALL_TARGET=install-osac" in SOURCE
    assert 'make -C "$INSTALLER_DIR" "$INSTALL_TARGET"' in SOURCE


@pytest.mark.parametrize(
    ("legacy_dns_class", "expected_dns_class"), [("", "dns.noop.dns"), ("dns.route53.dns", "dns.route53.dns")]
)
def test_upgrade_values_normalize_empty_legacy_dns_class(
    tmp_path: Path, legacy_dns_class: str, expected_dns_class: str
) -> None:
    helper = function_block("prepare_upgrade_values", "tenant_exists")
    installer = tmp_path / "installer"
    profile = installer / "values" / "bmaas-ci" / "instance.yaml"
    profile.parent.mkdir(parents=True)
    profile.write_text("clusterVersions:\n  versions: []\n")
    previous_values = tmp_path / "previous-values.json"
    previous_values.write_text(
        json.dumps({"aap": {"instanceGroups": {"clusterFulfillment": {"config": {"DNS_CLASS": legacy_dns_class}}}}})
    )
    script = f"""
set -euo pipefail
TEMP_DIR={shlex.quote(str(tmp_path))}
INSTALLER_DIR={shlex.quote(str(installer))}
OSAC_NAMESPACE=agentless-lab
OSAC_PROFILE=bmaas-ci
helm() {{ cat {shlex.quote(str(previous_values))}; }}
die() {{ printf '%s\\n' "$*" >&2; exit 1; }}
{helper}
prepare_upgrade_values
"""

    result = run_bash(tmp_path, script)
    assert result.returncode == 0, result.stderr
    upgraded = yaml.safe_load((tmp_path / "previous-helm-values.yaml").read_text())
    assert upgraded["aap"]["instanceGroups"]["clusterFulfillment"]["config"]["DNS_CLASS"] == expected_dns_class


def test_upgrade_values_translate_legacy_networking_for_the_bmaas_lab(tmp_path: Path) -> None:
    helper = function_block("prepare_upgrade_values", "tenant_exists")
    installer = tmp_path / "installer"
    profile = installer / "values" / "bmaas-ci" / "instance.yaml"
    profile.parent.mkdir(parents=True)
    profile.write_text(
        "global:\n"
        "  services:\n"
        "    caas: {enabled: false}\n"
        "    vmaas: {enabled: false}\n"
        "    bmaas: {enabled: true}\n"
        "    maas: {enabled: false}\n"
        "clusterVersions:\n  versions: []\n"
    )
    previous_values = tmp_path / "previous-values.json"
    previous_values.write_text(
        json.dumps(
            {
                "global": {
                    "expertOverrides": {"networkClass": True},
                    "services": {"caas": {"enabled": True}, "bmaas": {"enabled": True}},
                    "networking": {
                        "fabricManager": "agentless_net",
                        "k8sManager": "",
                        "netris": {"controllerUrl": "https://old.example.invalid"},
                        "networkClass": {"title": "old title", "description": "old description"},
                    },
                },
                "networkClass": {
                    "enabled": False,
                    "isDefault": True,
                    "defaults": {
                        "virtualNetworkIPv4Cidr": "10.200.0.0/16",
                        "subnetIPv4Cidr": "10.200.0.0/20",
                        "egressRules": [{"protocol": "PROTOCOL_ALL", "ipv4Cidr": "0.0.0.0/0"}],
                        "enableNatGateway": False,
                    },
                },
                "operator": {"controllers": {"networking": True, "networkingProvisioning": True}},
            }
        )
    )
    script = f"""
set -euo pipefail
TEMP_DIR={shlex.quote(str(tmp_path))}
INSTALLER_DIR={shlex.quote(str(installer))}
OSAC_NAMESPACE=agentless-lab
OSAC_PROFILE=bmaas-ci
helm() {{ cat {shlex.quote(str(previous_values))}; }}
die() {{ printf '%s\\n' "$*" >&2; exit 1; }}
{helper}
prepare_upgrade_values
"""

    result = run_bash(tmp_path, script)
    assert result.returncode == 0, result.stderr
    upgraded = yaml.safe_load((tmp_path / "previous-helm-values.yaml").read_text())
    assert "expertOverrides" not in upgraded["global"]
    assert "netris" not in upgraded["global"]["networking"]
    network_class = upgraded["global"]["networking"]["networkClass"]
    assert "title" not in network_class and "description" not in network_class
    assert network_class["defaults"]["virtualNetworkIPv4Cidr"] == "10.200.0.0/16"
    assert network_class["defaults"]["subnetIPv4Cidr"] == "10.200.0.0/20"
    assert "enableNatGateway" not in network_class["defaults"]
    assert "networkClass" not in upgraded
    assert upgraded["global"]["services"] == {
        "caas": {"enabled": False},
        "vmaas": {"enabled": False},
        "bmaas": {"enabled": True},
        "maas": {"enabled": False},
    }
    assert "networkingProvisioning" not in upgraded["operator"]["controllers"]


def test_full_suite_runs_attachment_lifecycle_after_creating_its_network_and_client():
    suite = function_block("run_full_suite", "run_virtual_network_suite")

    assert suite.index("create_external_ip_pool") < suite.index("run_external_ip_lifecycle")
    assert suite.index("run_subnet_dhcp_checks") < suite.index(
        "create_external_ip_attachment_test_network_and_client"
    )
    assert suite.index("create_external_ip_attachment_test_network_and_client") < suite.index(
        "run_external_ip_lifecycle"
    )
    assert suite.index("run_external_ip_lifecycle") < suite.index("run_nat_gateway_lifecycle")


def test_external_ip_suite_selects_attachment_dependencies_but_pool_suite_stays_scoped(tmp_path: Path) -> None:
    start = SOURCE.index('case "$VLAN_E2E_SUITE" in')
    end = SOURCE.index("\nnetnode() {", start)
    suite_flags = SOURCE[start:end]

    def resolve(suite: str) -> subprocess.CompletedProcess[str]:
        return run_bash(
            tmp_path,
            "set -euo pipefail\n"
            f'VLAN_E2E_SUITE="{suite}"\n'
            f"{suite_flags}\n"
            "printf '%s\\n' \"$SUITE_USES_VN $SUITE_USES_SUBNET $SUITE_USES_SUBNET_DHCP "
            "$SUITE_USES_POOL $SUITE_USES_CLI $SUITE_USES_EXTERNAL_IP "
            '$SUITE_USES_EXTERNAL_IP_ATTACHMENT $SUITE_USES_NAT_GATEWAY"\n',
        )

    result = resolve("external-ip")
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "true true true true true true true false"

    result = resolve("external-ip-pool")
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "false false false true false false false false"


def test_external_ip_probe_uses_upstream_route_and_allocated_external_ip(tmp_path: Path) -> None:
    route = function_block("add_external_ip_client_route", "remove_external_ip_client_route")
    probe = function_block("probe_external_ip_response", "assert_external_ip_attachment_provider_absent")
    events = tmp_path / "external-ip-probe.log"
    script = f"""
set -euo pipefail
CONTAINERLAB_UPSTREAM_ROUTER=upstream-router
MGMT_PREFIX=192.0.2
EXTERNAL_IP_CLIENT_ROUTE_INTERFACE=eth0
EXTERNAL_IP_TEST_LINK_NODE_ADDRESS=192.0.2.1
EXTERNAL_IP_CLIENT_ROUTE_GATEWAY=
EXTERNAL_IP_CLIENT_ROUTE_ADDRESSES=()
EXTERNAL_IP_RESPONSE_PORT=18080
EVENTS={shlex.quote(str(events))}
docker() {{
    printf '%s\\n' "$*" >>"$EVENTS"
    if [[ "$*" == *"wget "* ]]; then printf 'response-token\\n'; fi
}}
{route}
{probe}
add_external_ip_client_route 198.51.100.21
[[ "$(probe_external_ip_response 198.51.100.21)" == response-token ]]
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    operations = events.read_text().splitlines()
    assert any("ip route add 198.51.100.21/32 via 192.0.2.1 dev eth0" in line for line in operations)
    assert any("http://198.51.100.21:18080/osac-eia-response" in line for line in operations)
    assert all("10.250." not in line for line in operations)


def test_external_ip_cleanup_orders_detach_before_dependent_resources() -> None:
    cleanup = function_block("cleanup_created_virtual_networks", "export_dhcp_debug_artifacts")

    positions = [
        cleanup.index("cleanup_created_external_ip_attachments"),
        cleanup.index("remove_external_ip_client_routes"),
        cleanup.index("cleanup_created_external_ips"),
        cleanup.index("cleanup_created_bare_metal_instances"),
        cleanup.index("cleanup_created_subnets"),
        cleanup.index('delete virtualnetwork "$id"'),
        cleanup.index("cleanup_created_external_ip_pool"),
    ]
    assert positions == sorted(positions)


def test_nat_gateway_cleanup_precedes_clients_and_all_network_dependencies() -> None:
    cleanup = function_block("cleanup_created_virtual_networks", "export_dhcp_debug_artifacts")
    positions = [
        cleanup.index("cleanup_created_nat_gateways"),
        cleanup.index("cleanup_nat_gateway_endpoint"),
        cleanup.index("cleanup_created_external_ip_attachments"),
        cleanup.index("remove_external_ip_client_routes"),
        cleanup.index("cleanup_created_external_ips"),
        cleanup.index("cleanup_created_subnets"),
        cleanup.index('delete virtualnetwork "$id"'),
        cleanup.index("cleanup_created_external_ip_pool"),
        cleanup.index("restore_nat_gateway_uplink"),
        cleanup.index("restore_provider_inventory_config"),
    ]
    assert positions == sorted(positions)

    start = SOURCE.index("on_exit() {")
    end = SOURCE.index("\ntrap on_exit EXIT", start)
    on_exit = SOURCE[start:end]
    assert on_exit.index("cleanup_created_nat_gateways") < on_exit.index("cleanup_dhcp_clients_and_attachments")


def test_nat_gateway_subnet_readiness_is_independent_of_gateway_state() -> None:
    create = function_block("create_nat_gateway_subnet", "ensure_nat_gateway_dhcp_client")

    assert create.index("wait_for_subnet_cr_created") < create.index("wait_for_subnet_ready")
    assert "nat_gateway_wait_for_provider_sources" not in create
    assert "nat_gateway_assert_provider_rules" not in create


def test_nat_gateway_subnet_deletion_is_independent_of_gateway_state() -> None:
    delete = function_block("delete_subnet_by_id", "create_external_ip_pool")

    assert 'delete subnet "$id"' in delete
    assert delete.index('delete subnet "$id"') < delete.index("wait_for_subnet_deleted")
    assert "nat_gateway_wait_for_provider_sources" not in delete
    assert "nat_gateway_vlan_present_on_switches" not in delete


def test_nat_gateway_cleanup_discovery_scopes_crs_and_provider_identity() -> None:
    cleanup = function_block("prepare_suite_cleanup", "supervisor_service_status_is_absent")

    assert "nat_gateway_filter='this.metadata.name.startsWith(\"agentless-natgw-\")'" in cleanup
    assert 'nat_gateway_cr_json "$nat_gateway_id"' in cleanup
    nat_gateway_discovery = cleanup[cleanup.index("nat_gateway_items='[]'") : cleanup.index("pool_items='[]'")]
    assert 'external_ip_cr_json "$nat_gateway_eip_id" ""' in nat_gateway_discovery
    assert 'EXTERNAL_IP_POOL_ID="$pool_id"' in nat_gateway_discovery
    assert 'external_ip_pool_validate_cr_identity "$pool_cr" "$pool_id"' in nat_gateway_discovery
    assert 'external_ip_cr_json "$nat_gateway_eip_id" "$pool_id"' in nat_gateway_discovery
    assert '"osac.openshift.io/natgateway-contract-version"]' not in SOURCE
    assert ".[0].virtual_network_uid == $vn_uid" in cleanup
    assert ".[0].external_ip_uid == $eip_uid" in cleanup
    assert "test NATGateway provider row without a matching test CR" in cleanup


def test_nat_gateway_cleanup_uses_fulfillment_and_checks_provider_state() -> None:
    cleanup = function_block("delete_nat_gateway_and_verify", "cleanup_created_nat_gateways")

    assert 'network_task_entry "$gateway_cr" delete_nat_gateway' in cleanup
    assert 'if [[ "$job_state" == Failed || "$job_state" == Cancelled ]]' in cleanup
    assert '.status.taskInput' in cleanup
    assert 'delete natgateway "$id"' in cleanup
    assert 'nat_gateway_assert_provider_absent' in cleanup
    assert 'oc patch natgateway' not in cleanup
    assert 'hold_finalizer' not in cleanup
    assert 'nat_gateway_aap_job_details' not in cleanup


def test_external_ip_deletion_uses_fulfillment_without_direct_cr_patches() -> None:
    delete = function_block("delete_external_ip_and_verify", "run_external_ip_lifecycle")
    cleanup = function_block("cleanup_created_external_ips", "cleanup_created_external_ip_attachments")

    assert 'delete externalip "$id"' in delete
    assert 'external_ip_assert_state_absent "$uid" "$id"' in delete
    assert 'delete externalip "$id"' in cleanup
    assert 'oc patch externalip' not in delete
    assert 'oc patch externalip' not in cleanup
    assert 'hold_finalizer' not in delete
    assert 'hold_finalizer' not in cleanup


def test_nat_gateway_task_input_assertion_uses_dependency_snapshots(tmp_path: Path) -> None:
    helper = function_block("nat_gateway_assert_task_input", "nat_gateway_wait_for_ready")
    gateway_cr = {
        "metadata": {"generation": 3},
        "status": {
            "taskInput": {
                "resource": {
                    "kind": "NATGateway",
                    "id": "natgateway-id",
                    "metadata": {"generation": 3},
                    "spec": {},
                },
                "virtual_network": {
                    "id": "virtualnetwork-id",
                    "spec": {"ipv4Cidr": "10.250.0.0/16"},
                },
                "external_ip": {
                    "id": "externalip-id",
                    "address": "198.18.1.10",
                },
                "nat_gateway_context": {
                    "external_ip": {
                        "fulfillment_id": "externalip-id",
                        "address": "198.18.1.10",
                    },
                    "virtual_network": {
                        "fulfillment_id": "virtualnetwork-id",
                        "ipv4_cidr": "10.250.0.0/16",
                    },
                },
            }
        },
    }
    external_ip_cr = {"status": {"address": "198.18.1.10"}}
    virtual_network_cr = {"spec": {"ipv4Cidr": "10.250.0.0/16"}}
    malformed_gateway_cr = json.loads(json.dumps(gateway_cr))
    malformed_gateway_cr["status"]["taskInput"]["resource"]["spec"] = {
        "externalIP": "externalip-id"
    }
    valid_script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
{helper}
nat_gateway_assert_task_input {shlex.quote(json.dumps(gateway_cr))} \\
    {shlex.quote(json.dumps(external_ip_cr))} \\
    {shlex.quote(json.dumps(virtual_network_cr))} natgateway-id externalip-id virtualnetwork-id
"""
    malformed_script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
{helper}
nat_gateway_assert_task_input {shlex.quote(json.dumps(malformed_gateway_cr))} \\
    {shlex.quote(json.dumps(external_ip_cr))} \\
    {shlex.quote(json.dumps(virtual_network_cr))} natgateway-id externalip-id virtualnetwork-id
"""

    result = run_bash(tmp_path, valid_script)

    assert result.returncode == 0, result.stderr

    malformed_result = run_bash(tmp_path, malformed_script)

    assert malformed_result.returncode != 0
    assert "stored task input does not match" in malformed_result.stderr


def test_nat_gateway_endpoint_cleanup_matches_docker_resolved_router_id(tmp_path: Path) -> None:
    cleanup = function_block("cleanup_nat_gateway_endpoint", "assert_external_ip_attachment_provider_absent")
    events = tmp_path / "endpoint-cleanup.log"
    script = f"""
set -euo pipefail
CLEANUP_MODE=true
NAT_GATEWAY_ENDPOINT_CREATED_BY_RUN=false
NAT_GATEWAY_ENDPOINT_CONTAINER=osac-natgw-source-endpoint
NAT_GATEWAY_RESPONSE_TOKEN=test-token
CONTAINERLAB_UPSTREAM_ROUTER=clab-agentless-net-lab-upstream-router
EVENTS={shlex.quote(str(events))}
docker() {{
    if [[ "$1" == inspect && "$2" == -f ]]; then
        case "$4" in
            "$NAT_GATEWAY_ENDPOINT_CONTAINER")
                if [[ "$3" == *e2e-owner* ]]; then
                    printf 'agentless-natgateway'
                elif [[ "$3" == *NetworkMode* ]]; then
                    printf 'container:router-container-id'
                else
                    return 1
                fi
                ;;
            "$CONTAINERLAB_UPSTREAM_ROUTER") printf 'router-container-id' ;;
            *) return 1 ;;
        esac
    elif [[ "$1" == inspect && "$2" == "$NAT_GATEWAY_ENDPOINT_CONTAINER" ]]; then
        return 0
    elif [[ "$1" == rm && "$2" == -f ]]; then
        printf '%s\\n' "$*" >"$EVENTS"
    else
        return 1
    fi
}}
{cleanup}
cleanup_nat_gateway_endpoint
[[ "$NAT_GATEWAY_ENDPOINT_CREATED_BY_RUN" == false ]]
[[ -z "$NAT_GATEWAY_ENDPOINT_CONTAINER" ]]
[[ -z "$NAT_GATEWAY_RESPONSE_TOKEN" ]]
"""

    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert events.read_text().strip() == "rm -f osac-natgw-source-endpoint"


def test_external_ip_cr_lookup_can_resolve_pool_during_recovery(tmp_path: Path) -> None:
    helper = function_block("external_ip_cr_json", "external_ip_attachment_crs_json")
    external_ip_id = "22222222-2222-4222-8222-222222222222"
    pool_id = "33333333-3333-4333-8333-333333333333"
    external_ip = {
        "items": [
            {
                "metadata": {
                    "name": "externalip-abcd1",
                    "namespace": "agentless-lab",
                    "labels": {"osac.openshift.io/externalip-uuid": external_ip_id},
                    "annotations": {
                        "osac.openshift.io/tenant": "agentless-lab",
                    },
                },
                "spec": {"pool": pool_id},
                "status": {"networkManagers": {"fabric": {"name": "agentless_net"}}},
            }
        ]
    }
    script = f"""
set -euo pipefail
OSAC_TENANT=agentless-lab
NETWORKING_NAMESPACE=agentless-lab
EXTERNAL_IP_POOL_ID=
external_ip_crs_json() {{ printf '%s\\n' "$EXTERNAL_IP_CR_JSON"; }}
die() {{ printf '%s\\n' "$*" >&2; exit 1; }}
{helper}
external_ip_cr_json {external_ip_id} ""
"""

    result = run_bash(tmp_path, script, {"EXTERNAL_IP_CR_JSON": json.dumps(external_ip)})

    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout)["spec"]["pool"] == pool_id


def test_nat_gateway_cr_lookup_accepts_controller_generated_cr_name(tmp_path: Path) -> None:
    nat_gateway_id = "11111111-1111-4111-8111-111111111111"
    resource = {
        "items": [
            {
                "metadata": {
                    "name": "natgateway-hgwmf",
                    "namespace": "agentless-lab",
                    "labels": {"osac.openshift.io/natgateway-uuid": nat_gateway_id},
                    "annotations": {
                        "osac.openshift.io/tenant": "agentless-lab",
                    },
                },
                "spec": {"virtualNetwork": "vn-id", "externalIP": "eip-id"},
                "status": {"networkManagers": {"fabric": {"name": "agentless_net"}}},
            }
        ]
    }
    helper = function_block("nat_gateway_cr_json", "baremetal_instance_crs_json")
    script = f"""
set -euo pipefail
OSAC_TENANT=agentless-lab
NETWORKING_NAMESPACE=agentless-lab
nat_gateway_crs_json() {{ printf '%s\\n' "$CR_JSON"; }}
die() {{ printf '%s\\n' "$*" >&2; exit 1; }}
{helper}
nat_gateway_cr_json {nat_gateway_id} vn-id eip-id
"""

    result = run_bash(tmp_path, script, {"CR_JSON": json.dumps(resource)})

    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout)["metadata"]["name"] == "natgateway-hgwmf"


def test_nat_gateway_uplink_override_and_restore_are_guarded() -> None:
    configure = function_block("configure_nat_gateway_uplink", "restore_nat_gateway_uplink")
    restore = function_block("restore_nat_gateway_uplink", "remove_netnode_public_key")

    assert '"/metadata/resourceVersion",value:$rv' in configure
    assert '"/data/AGENTLESS_NET_EXTERNAL_INTERFACE",value:"eth2"' in configure
    assert "original_annotations_present" in configure
    assert '"/metadata/resourceVersion",value:$rv' in restore
    assert '"/data/AGENTLESS_NET_EXTERNAL_INTERFACE",value:"eth2"' in restore
    assert "$backup[0].original_present" in restore
    assert "annotations_empty_after_restore" in restore
    assert "NATGateway uplink override changed; preserving its current ConfigMap value" in restore


@pytest.mark.parametrize("original_value", [None, "eth1"])
def test_nat_gateway_cleanup_recovers_override_after_upgrade_restores_original(
    tmp_path: Path, original_value: str | None
) -> None:
    configure = function_block("configure_nat_gateway_uplink", "restore_nat_gateway_uplink")
    restore = function_block("restore_nat_gateway_uplink", "remove_netnode_public_key")
    temp_dir = tmp_path / "uplink-recovery"
    temp_dir.mkdir()
    owner_key = "osac.openshift.io/vlan-e2e-natgw-uplink-owner"
    backup_key = "osac.openshift.io/vlan-e2e-natgw-uplink-original"
    owner = "vlan-e2e-natgw-old-run"
    backup = {
        "owner": owner,
        "original_present": original_value is not None,
        "original_value": original_value or "",
        "original_annotations_present": False,
    }
    data = {"OTHER_SETTING": "preserve"}
    if original_value is not None:
        data["AGENTLESS_NET_EXTERNAL_INTERFACE"] = original_value
    initial = json.dumps(
        {
            "metadata": {"resourceVersion": "10", "annotations": {owner_key: owner, backup_key: json.dumps(backup)}},
            "data": data,
        }
    )
    script = f"""
set -euo pipefail
SUITE_USES_NAT_GATEWAY=true
CLEANUP_MODE=true
DHCP_CLIENT_PREFIX=old-run
NAT_GATEWAY_UPLINK_OWNER_ANNOTATION={shlex.quote(owner_key)}
NAT_GATEWAY_UPLINK_BACKUP_ANNOTATION={shlex.quote(backup_key)}
NAT_GATEWAY_UPLINK_CHANGED_BY_RUN=false
NAT_GATEWAY_UPLINK_BACKUP=
NAT_GATEWAY_UPLINK_OWNER=
NAT_GATEWAY_UPLINK_EXPECTED=
AAP_NETWORKING_SECRET=network-fulfillment-ig
OSAC_NAMESPACE=agentless-lab
TEMP_DIR={shlex.quote(str(temp_dir))}
PATCH_COUNT=0
RECOVERY_PATCH_FILE=
RESTORE_PATCH_FILE=
die() {{ printf '%s\\n' "$*" >&2; exit 1; }}
info() {{ :; }}
oc() {{
    if [[ "$1" == get ]]; then
        case "$PATCH_COUNT" in
            0) jq -c . <<<"$INITIAL_CONFIG_MAP" ;;
            1) jq -cn --argjson initial "$INITIAL_CONFIG_MAP" '
                  $initial
                  | .metadata.resourceVersion = "12"
                  | .data.AGENTLESS_NET_EXTERNAL_INTERFACE = "eth2"' ;;
            2) jq -cn --argjson initial "$INITIAL_CONFIG_MAP" '
                  $initial
                  | .metadata.resourceVersion = "13"
                  | del(.metadata.annotations)' ;;
        esac
    elif [[ "$1" == patch ]]; then
        PATCH_COUNT=$((PATCH_COUNT + 1))
        for argument in "$@"; do
            case "$argument" in
                --patch-file=*)
                    if [[ "$PATCH_COUNT" == 1 ]]; then
                        RECOVERY_PATCH_FILE="${{argument#*=}}"
                    else
                        RESTORE_PATCH_FILE="${{argument#*=}}"
                    fi
                    ;;
            esac
        done
    else
        return 1
    fi
}}
{configure}
{restore}
configure_nat_gateway_uplink
[[ "$NAT_GATEWAY_UPLINK_CHANGED_BY_RUN" == true ]]
restore_nat_gateway_uplink
[[ "$NAT_GATEWAY_UPLINK_CHANGED_BY_RUN" == false ]]
[[ "$PATCH_COUNT" == 2 ]]
jq -e --arg rv 10 'any(.[]; .op == "test" and .path == "/metadata/resourceVersion" and .value == $rv)' \\
    "$RECOVERY_PATCH_FILE" >/dev/null
jq -e --arg owner_key "/metadata/annotations/osac.openshift.io~1vlan-e2e-natgw-uplink-owner" \\
    --arg owner {shlex.quote(owner)} \\
    'any(.[]; .op == "test" and .path == $owner_key and .value == $owner)' \\
    "$RECOVERY_PATCH_FILE" >/dev/null
jq -e --arg backup_key "/metadata/annotations/osac.openshift.io~1vlan-e2e-natgw-uplink-original" \\
    --arg backup {shlex.quote(json.dumps(backup))} \\
    'any(.[]; .op == "test" and .path == $backup_key and .value == $backup)' \\
    "$RECOVERY_PATCH_FILE" >/dev/null
jq -e 'any(.[]; .op == "add" and .path == "/data/AGENTLESS_NET_EXTERNAL_INTERFACE" and .value == "eth2")' \\
    "$RECOVERY_PATCH_FILE" >/dev/null
jq -e --arg rv 12 'any(.[]; .op == "test" and .path == "/metadata/resourceVersion" and .value == $rv)' \\
    "$RESTORE_PATCH_FILE" >/dev/null
"""
    result = run_bash(tmp_path, script, {"INITIAL_CONFIG_MAP": initial})

    assert result.returncode == 0, result.stderr
    recovery_patch = json.loads((temp_dir / "nat-gateway-uplink-recovery-patch.json").read_text())
    if original_value is not None:
        assert any(
            operation.get("op") == "test"
            and operation.get("path") == "/data/AGENTLESS_NET_EXTERNAL_INTERFACE"
            and operation.get("value") == original_value
            for operation in recovery_patch
        )
    restore_patch = json.loads((temp_dir / "nat-gateway-uplink-restore.json").read_text())
    assert (
        any(
            operation.get("op") == "remove" and operation.get("path") == "/data/AGENTLESS_NET_EXTERNAL_INTERFACE"
            for operation in restore_patch
        )
        if original_value is None
        else any(
            operation.get("op") == "replace"
            and operation.get("path") == "/data/AGENTLESS_NET_EXTERNAL_INTERFACE"
            and operation.get("value") == original_value
            for operation in restore_patch
        )
    )


@pytest.mark.parametrize("original_value", [None, "eth1"])
def test_nat_gateway_uplink_override_restores_the_original_configmap(
    tmp_path: Path, original_value: str | None
) -> None:
    configure = function_block("configure_nat_gateway_uplink", "restore_nat_gateway_uplink")
    restore = function_block("restore_nat_gateway_uplink", "remove_netnode_public_key")
    temp_dir = tmp_path / "uplink-override"
    temp_dir.mkdir()
    data = {"OTHER_SETTING": "preserve"}
    if original_value is not None:
        data["AGENTLESS_NET_EXTERNAL_INTERFACE"] = original_value
    initial = json.dumps({"metadata": {"resourceVersion": "10"}, "data": data})
    script = f"""
set -euo pipefail
SUITE_USES_NAT_GATEWAY=true
CLEANUP_MODE=false
DHCP_CLIENT_PREFIX=test-run
NAT_GATEWAY_UPLINK_OWNER_ANNOTATION=osac.openshift.io/vlan-e2e-natgw-uplink-owner
NAT_GATEWAY_UPLINK_BACKUP_ANNOTATION=osac.openshift.io/vlan-e2e-natgw-uplink-original
NAT_GATEWAY_UPLINK_CHANGED_BY_RUN=false
NAT_GATEWAY_UPLINK_BACKUP=
NAT_GATEWAY_UPLINK_OWNER=
NAT_GATEWAY_UPLINK_EXPECTED=
AAP_NETWORKING_SECRET=network-fulfillment-ig
OSAC_NAMESPACE=agentless-lab
TEMP_DIR={shlex.quote(str(temp_dir))}
PATCH_COUNT=0
CONFIG_PATCH_FILE=
RESTORE_PATCH_FILE=
OWNER_PATCH_PATH=/metadata/annotations/osac.openshift.io~1vlan-e2e-natgw-uplink-owner
BACKUP_PATCH_PATH=/metadata/annotations/osac.openshift.io~1vlan-e2e-natgw-uplink-original
die() {{ printf '%s\\n' "$*" >&2; exit 1; }}
info() {{ :; }}
oc() {{
    if [[ "$1" == get ]]; then
        case "$PATCH_COUNT" in
            0|2) jq -c . <<<"$INITIAL_CONFIG_MAP" ;;
            1)
                owner="$(jq -r --arg path "$OWNER_PATCH_PATH" \
                    '[.[] | select(.path == $path)][0].value' "$CONFIG_PATCH_FILE")"
                backup="$(jq -r --arg path "$BACKUP_PATCH_PATH" \
                    '[.[] | select(.path == $path)][0].value' "$CONFIG_PATCH_FILE")"
                jq -cn --argjson initial "$INITIAL_CONFIG_MAP" --arg owner "$owner" --arg backup "$backup" '
                  $initial
                  | .metadata.resourceVersion = "12"
                  | .metadata.annotations = ((.metadata.annotations // {{}}) + {{
                      "osac.openshift.io/vlan-e2e-natgw-uplink-owner": $owner,
                      "osac.openshift.io/vlan-e2e-natgw-uplink-original": $backup
                    }})
                  | .data.AGENTLESS_NET_EXTERNAL_INTERFACE = "eth2"'
                ;;
        esac
    elif [[ "$1" == patch ]]; then
        PATCH_COUNT=$((PATCH_COUNT + 1))
        for argument in "$@"; do
            case "$argument" in
                --patch-file=*)
                    if [[ "$PATCH_COUNT" == 1 ]]; then
                        CONFIG_PATCH_FILE="${{argument#*=}}"
                    else
                        RESTORE_PATCH_FILE="${{argument#*=}}"
                    fi
                    ;;
            esac
        done
    else
        return 1
    fi
}}
{configure}
{restore}
configure_nat_gateway_uplink
restore_nat_gateway_uplink
[[ "$NAT_GATEWAY_UPLINK_CHANGED_BY_RUN" == false ]]
[[ "$PATCH_COUNT" == 2 ]]
jq -e --arg rv 10 'any(.[]; .op == "test" and .path == "/metadata/resourceVersion" and .value == $rv)' \
    "$CONFIG_PATCH_FILE" >/dev/null
jq -e --arg rv 12 'any(.[]; .op == "test" and .path == "/metadata/resourceVersion" and .value == $rv)' \
    "$RESTORE_PATCH_FILE" >/dev/null
"""
    result = run_bash(tmp_path, script, {"INITIAL_CONFIG_MAP": initial})

    assert result.returncode == 0, result.stderr
    restore_patch = json.loads((temp_dir / "nat-gateway-uplink-restore.json").read_text())
    data_path = "/data/AGENTLESS_NET_EXTERNAL_INTERFACE"
    if original_value is None:
        assert any(
            operation.get("op") == "remove" and operation.get("path") == data_path
            for operation in restore_patch
        )
        assert any(
            operation.get("op") == "remove" and operation.get("path") == "/metadata/annotations"
            for operation in restore_patch
        )
    else:
        assert any(
            operation.get("op") == "replace"
            and operation.get("path") == data_path
            and operation.get("value") == original_value
            for operation in restore_patch
        )


def test_failed_nat_gateway_cleanup_preserves_all_dependencies(tmp_path: Path) -> None:
    cleanup = function_block("cleanup_created_virtual_networks", "export_dhcp_debug_artifacts")
    events = tmp_path / "failed-nat-gateway-cleanup.log"
    script = f"""
set -euo pipefail
CLEANUP_MODE=false
CLEANUP_DISCOVERY_COMPLETE=false
CLEANUP_PENDING_POOL_IDS=()
SUITE_USES_NAT_GATEWAY=true
CREATED_NAT_GATEWAY_IDS=(natgateway-id)
CREATED_EXTERNAL_IP_ATTACHMENT_IDS=()
CREATED_EXTERNAL_IP_IDS=(external-ip-id)
CREATED_BARE_METAL_INSTANCE_IDS=(bmi-id)
CREATED_SUBNET_IDS=(subnet-id)
CREATED_IDS=()
TEMP_DIR=/tmp
CLI_BIN=/bin/true
CLI_CONFIG_DIR=/tmp
EXTERNAL_IP_POOL_PENDING_CLEANUP=true
PRESERVE_E2E_RECOVERY_ARTIFACTS=false
EVENTS={shlex.quote(str(events))}
cleanup_created_nat_gateways() {{ printf 'nat-gateway\\n' >>"$EVENTS"; return 1; }}
cleanup_nat_gateway_endpoint() {{ printf 'endpoint\\n' >>"$EVENTS"; return 0; }}
cleanup_created_external_ip_attachments() {{ printf 'attachment\\n' >>"$EVENTS"; return 0; }}
remove_external_ip_client_routes() {{ printf 'route\\n' >>"$EVENTS"; return 0; }}
cleanup_created_external_ips() {{ printf 'external-ip\\n' >>"$EVENTS"; return 0; }}
cleanup_created_external_ip_pool() {{ printf 'pool\\n' >>"$EVENTS"; return 0; }}
cleanup_created_bare_metal_instances() {{ printf 'bmi\\n' >>"$EVENTS"; return 0; }}
cleanup_created_subnets() {{ printf 'subnet\\n' >>"$EVENTS"; return 0; }}
restore_nat_gateway_uplink() {{ printf 'uplink\\n' >>"$EVENTS"; return 0; }}
restore_provider_inventory_config() {{ printf 'inventory\\n' >>"$EVENTS"; return 0; }}
info() {{ :; }}
{cleanup}
if cleanup_created_virtual_networks 0; then exit 1; fi
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert events.read_text().splitlines() == ["nat-gateway"]


def test_failed_attachment_detach_preserves_all_dependent_resources(tmp_path: Path) -> None:
    cleanup = function_block("cleanup_created_virtual_networks", "export_dhcp_debug_artifacts")
    events = tmp_path / "failed-attachment-cleanup.log"
    script = f"""
set -euo pipefail
CLEANUP_MODE=false
CLEANUP_DISCOVERY_COMPLETE=false
CLEANUP_PENDING_POOL_IDS=()
SUITE_USES_NAT_GATEWAY=false
CREATED_EXTERNAL_IP_ATTACHMENT_IDS=(attachment-id)
CREATED_NAT_GATEWAY_IDS=()
CREATED_EXTERNAL_IP_IDS=(external-ip-id)
CREATED_BARE_METAL_INSTANCE_IDS=(bmi-id)
CREATED_SUBNET_IDS=(subnet-id)
CREATED_IDS=(vn-id)
TEMP_DIR=/tmp
CLI_BIN=
CLI_CONFIG_DIR=
EXTERNAL_IP_POOL_PENDING_CLEANUP=true
PRESERVE_E2E_RECOVERY_ARTIFACTS=false
EVENTS={shlex.quote(str(events))}
cleanup_created_external_ip_attachments() {{ printf 'detach\\n' >>"$EVENTS"; return 1; }}
remove_external_ip_client_routes() {{ printf 'route\\n' >>"$EVENTS"; return 0; }}
cleanup_created_external_ips() {{ printf 'external-ip\\n' >>"$EVENTS"; return 0; }}
cleanup_created_external_ip_pool() {{ printf 'pool\\n' >>"$EVENTS"; return 0; }}
cleanup_created_bare_metal_instances() {{ printf 'bmi\\n' >>"$EVENTS"; return 0; }}
cleanup_created_subnets() {{ printf 'subnet\\n' >>"$EVENTS"; return 0; }}
info() {{ :; }}
{cleanup}
if cleanup_created_virtual_networks 0; then exit 1; fi
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert events.read_text().splitlines() == ["detach"]


def test_standalone_external_ip_cleanup_is_idempotent_for_absent_attachment(tmp_path: Path) -> None:
    remove_id = function_block("external_ip_attachment_remove_created_id", "delete_external_ip_attachment_and_verify")
    cleanup = function_block("cleanup_created_external_ip_attachments", "remove_external_ip_client_routes")
    script = f"""
set -euo pipefail
CLI_BIN=/bin/true
CLI_CONFIG_DIR=/tmp
CREATED_EXTERNAL_IP_ATTACHMENT_IDS=(already-removed)
CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_IDS=()
CREATED_SYNTHETIC_EXTERNAL_IP_ATTACHMENT_UIDS=()
CREATED_EXTERNAL_IP_IDS=()
CREATED_BARE_METAL_INSTANCE_IDS=()
state_snapshot() {{ printf '{{"external_ip_attachments":[]}}\\n'; }}
external_ip_attachment_crs_json() {{ printf '{{"items":[]}}\\n'; }}
{remove_id}
{cleanup}
cleanup_created_external_ip_attachments
[[ "${{#CREATED_EXTERNAL_IP_ATTACHMENT_IDS[@]}}" == 0 ]]
"""
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr


def test_external_ip_state_snapshot_and_peer_checks_include_attachments() -> None:
    assert '"external_ip_attachments": attachments' in SOURCE
    assert "external_ip_attachments external_ip_attachments" not in SOURCE
    assert "network_attachment_ports" in SOURCE
    assert "deleted_resources" in SOURCE
    assert '"state_contract": metadata[0][1]' in SOURCE
    assert 'peer_state="$(external_ip_attachment_state_entry' in SOURCE
    assert "changed its peer attachment state" in SOURCE


def test_external_ip_attachment_uses_a_synthetic_dhcp_client_target() -> None:
    setup = function_block(
        "create_external_ip_attachment_test_network_and_client", "cleanup_created_bare_metal_instances"
    )

    assert 'client="$EXTERNAL_IP_SYNTHETIC_CLIENT"' in setup
    assert 'attach_client_to_subnet "$client" "$EXTERNAL_IP_ATTACHMENT_SUBNET_ID"' in setup
    assert 'discover_client_dhcp_lease "$client"' in setup
    assert 'EXTERNAL_IP_SYNTHETIC_TARGET_UID="$EXTERNAL_IP_SYNTHETIC_TARGET_ID"' in setup
    assert 'EXTERNAL_IP_SYNTHETIC_TARGET_IP=' in setup
    assert 'create baremetalinstance' not in setup
    assert 'catalog-item' not in setup
    assert '"kind": "BareMetalInstance"' not in setup


def test_external_ip_synthetic_target_serves_the_expected_response() -> None:
    setup = function_block(
        "create_external_ip_attachment_test_network_and_client", "cleanup_created_bare_metal_instances"
    )

    assert 'docker cp "$response_file" "$container:/tmp/osac-eia-response"' in setup
    assert 'docker exec -d "$container" busybox httpd' in setup
    assert '"http://127.0.0.1:${EXTERNAL_IP_RESPONSE_PORT}/osac-eia-response"' in setup
    assert '[[ "$response" == "$EXTERNAL_IP_RESPONSE_TOKEN" ]]' in setup


def test_attachment_cleanup_discovery_checks_prefix_tenant_and_parent_scope() -> None:
    cleanup = function_block("prepare_suite_cleanup", "supervisor_service_status_is_absent")

    assert "bmi_filter='this.metadata.name.startsWith(\"agentless-eip-bmi-\")'" in cleanup
    assert "attachment_filter='this.metadata.name.startsWith(\"agentless-eip-attach-\")'" in cleanup
    assert "all(.[]; .metadata.tenant == $tenant" in cleanup
    assert "references an ExternalIP outside the test name scope" in cleanup
    assert "references a BMI outside the test name scope" in cleanup


def test_state_snapshot_enforces_api_id_schema_and_reports_new_tables(tmp_path: Path) -> None:
    helper = function_block("state_snapshot", "save_current_state")
    body_start = helper.index("<<'PY'\n") + len("<<'PY'\n")
    body_end = helper.index("\nPY\n", body_start)
    snapshot_code = helper[body_start:body_end]

    def create_state(path: Path, *, marker: str = "network-manager-api-id-v1", unknown_table: bool = False) -> None:
        connection = sqlite3.connect(path)
        connection.executescript(
            """
            CREATE TABLE virtual_networks (uid TEXT, tenant_id TEXT, virtual_network_cidr TEXT,
              namespace_name TEXT, namespace_interface TEXT, host_interface TEXT,
              transit_cidr TEXT, transit_start INTEGER, payload TEXT);
            CREATE TABLE subnets (uid TEXT, virtual_network_uid TEXT, tenant_id TEXT, vlan_id INTEGER,
              vlan_interface TEXT, ipv4_cidr TEXT, phase TEXT, payload TEXT);
            CREATE TABLE external_ip_pools (uid TEXT, fulfillment_id TEXT, tenant_id TEXT,
              ip_family TEXT, ipv4_cidr TEXT);
            CREATE TABLE external_ips (uid TEXT, fulfillment_id TEXT, tenant_id TEXT,
              pool_uid TEXT, address TEXT);
            CREATE TABLE attachments (uid TEXT, fulfillment_id TEXT, tenant_id TEXT,
              external_ip_uid TEXT, virtual_network_uid TEXT, subnet_uid TEXT,
              external_address TEXT, phase TEXT, payload TEXT);
            CREATE TABLE nat_gateways (uid TEXT, fulfillment_id TEXT, tenant_id TEXT,
              external_ip_uid TEXT, virtual_network_uid TEXT, external_address TEXT,
              phase TEXT, payload TEXT);
            CREATE TABLE network_attachments (uid TEXT, tenant_id TEXT, virtual_network_uid TEXT,
              subnet_uid TEXT, host_name TEXT, interface_name TEXT, mac_address TEXT,
              address TEXT, phase TEXT, payload TEXT);
            CREATE TABLE network_attachment_ports (switch_name TEXT, port_name TEXT, attachment_uid TEXT);
            CREATE TABLE deleted_resources (kind TEXT, uid TEXT, tenant_id TEXT);
            CREATE TABLE state_metadata (key TEXT, value TEXT);
            """
        )
        connection.execute("INSERT INTO state_metadata VALUES ('contract', ?)", (marker,))
        attachment = {
            "uid": "attachment-id",
            "tenant_id": "test-tenant",
            "virtual_network_uid": "vn-api-id",
            "subnet_uid": "subnet-api-id",
            "host_name": "osac-e2e-a1",
            "interface_name": "eth0",
            "mac_address": "02:00:00:00:00:01",
            "address": "10.0.1.2",
            "phase": "ready",
            "ports": [{"switch_name": "leaf-1", "port_name": "swp2", "selected": True, "fabric": True}],
        }
        connection.execute(
            "INSERT INTO network_attachments VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (attachment["uid"], attachment["tenant_id"], attachment["virtual_network_uid"],
             attachment["subnet_uid"], attachment["host_name"], attachment["interface_name"],
             attachment["mac_address"], attachment["address"], attachment["phase"], json.dumps(attachment)),
        )
        connection.execute("INSERT INTO network_attachment_ports VALUES (?, ?, ?)", ("leaf-1", "swp2", "attachment-id"))
        connection.execute("INSERT INTO deleted_resources VALUES (?, ?, ?)", ("Subnet", "deleted-subnet-id", "test-tenant"))
        connection.execute(
            "INSERT INTO attachments VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            ("eia-api-id", "eia-api-id", "test-tenant", "eip-api-id", "vn-api-id", "subnet-api-id",
             "198.51.100.21", "ready", json.dumps({"context": {"destination": {"address": "10.0.1.2"}}})),
        )
        connection.execute(
            "INSERT INTO nat_gateways VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            ("nat-api-id", "nat-api-id", "test-tenant", "eip-api-id", "vn-api-id",
             "198.51.100.22", "ready", json.dumps({"phase": "ready"})),
        )
        if unknown_table:
            connection.execute("CREATE TABLE unexpected (value TEXT)")
        connection.execute("PRAGMA user_version=1")
        connection.commit()
        connection.close()

    def read_state(path: Path) -> dict[str, object]:
        result = subprocess.run(
            [sys.executable, "-", str(path)], input=snapshot_code, capture_output=True, text=True, check=True
        )
        return json.loads(result.stdout)

    current_schema = tmp_path / "current.sqlite3"
    create_state(current_schema)
    snapshot = read_state(current_schema)
    assert snapshot["state_contract"] == "network-manager-api-id-v1"
    assert snapshot["identity_semantics"] == "api-id"
    assert snapshot["network_attachments"][0]["api_id"] == "attachment-id"
    assert snapshot["network_attachment_ports"] == [
        {"switch_name": "leaf-1", "port_name": "swp2", "attachment_uid": "attachment-id", "attachment_api_id": "attachment-id"}
    ]
    assert snapshot["deleted_resources"] == [
        {"kind": "Subnet", "uid": "deleted-subnet-id", "api_id": "deleted-subnet-id", "tenant_id": "test-tenant"}
    ]
    assert snapshot["external_ip_attachments"][0]["api_id"] == "eia-api-id"
    assert snapshot["nat_gateways"][0]["api_id"] == "nat-api-id"

    missing = read_state(tmp_path / "missing.sqlite3")
    assert missing["schema_version"] == 0
    assert missing["network_attachments"] == []
    assert missing["deleted_resources"] == []

    bad_marker = tmp_path / "bad-marker.sqlite3"
    create_state(bad_marker, marker="legacy-uid-v1")
    result = subprocess.run(
        [sys.executable, "-", str(bad_marker)], input=snapshot_code, capture_output=True, text=True, check=False
    )
    assert result.returncode != 0
    assert "contract marker" in result.stderr

    unknown_schema = tmp_path / "unknown-schema.sqlite3"
    create_state(unknown_schema, unknown_table=True)
    result = subprocess.run(
        [sys.executable, "-", str(unknown_schema)], input=snapshot_code, capture_output=True, text=True, check=False
    )
    assert result.returncode != 0
    assert "tables do not match" in result.stderr


def test_suite_flags_select_the_same_scope_for_run_and_cleanup(tmp_path):
    start = SOURCE.index("SUITE_SELECTED=false")
    end = SOURCE.index('\ncase "$VLAN_E2E_SUITE" in', start)
    parser = SOURCE[start:end]

    def parse(args):
        quoted_args = " ".join(shlex.quote(arg) for arg in args)
        script = (
            "set -euo pipefail\n"
            "VLAN_E2E_SUITE=full\n"
            "CLEANUP_MODE=false\n"
            "usage() { :; }\n"
            "argument_error() { printf 'ERROR: %s\\n' \"$1\" >&2; exit 2; }\n"
            f"set -- {quoted_args}\n"
            f"{parser}\n"
            "printf 'cleanup=%s suite=%s\\n' \"$CLEANUP_MODE\" \"$VLAN_E2E_SUITE\"\n"
        )
        return run_bash(tmp_path, script)

    result = parse(["--subnet-dhcp"])
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "cleanup=false suite=subnet-dhcp"

    result = parse(["--cleanup", "--subnet-dhcp"])
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "cleanup=true suite=subnet-dhcp"

    result = parse(["--virtual-network"])
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "cleanup=false suite=virtual-network"

    result = parse(["--cleanup", "--virtual-network"])
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "cleanup=true suite=virtual-network"

    result = parse(["--external-ip"])
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "cleanup=false suite=external-ip"

    result = parse(["--cleanup", "--external-ip"])
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "cleanup=true suite=external-ip"

    result = parse(["--nat-gateway"])
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "cleanup=false suite=nat-gateway"

    result = parse(["--cleanup", "--nat-gateway"])
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "cleanup=true suite=nat-gateway"

    result = parse(["--cleanup", "--suite", "external-ip-pool"])
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "cleanup=true suite=external-ip-pool"

    result = parse(["--external-ip-pool"])
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "cleanup=false suite=external-ip-pool"

    result = parse(["--cleanup", "--external-ip-pool"])
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "cleanup=true suite=external-ip-pool"

    result = parse(["--subnet"])
    assert result.returncode == 2
    assert "unexpected argument: --subnet" in result.stderr


def test_cleanup_name_filter_scopes_to_runner_prefix_and_explicit_network_name(tmp_path):
    helper = function_block("cleanup_name_filter", "cleanup_array_json")
    script = (
        "set -euo pipefail\n"
        f"{helper}\n"
        "cleanup_name_filter agentless-smoke-vn- custom-vn\n"
    )
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == (
        '(this.metadata.name.startsWith("agentless-smoke-vn-") || '
        'this.metadata.name.startsWith("custom-vn"))'
    )


def test_cleanup_subnet_parent_id_accepts_fulfillment_and_kubernetes_field_names(tmp_path):
    helper = function_block("cleanup_subnet_parent_id", "cleanup_name_filter")
    fixtures = (
        {"spec": {"virtual_network": {"id": "fulfillment-vn"}}},
        {"spec": {"virtualNetwork": "legacy-vn"}},
    )
    calls = "\n".join(
        f"cleanup_subnet_parent_id {shlex.quote(json.dumps(fixture))}"
        for fixture in fixtures
    )
    result = run_bash(tmp_path, f"set -euo pipefail\n{helper}\n{calls}\n")

    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ["fulfillment-vn", "legacy-vn"]


def test_cleanup_mode_is_standalone_and_skips_deployment_stages():
    up_start = INFRA_SOURCE.index("\nvlan_infra_up() {")
    up_end = INFRA_SOURCE.index("\nvlan_infra_prepare_cleanup() {", up_start)
    deployment_block = INFRA_SOURCE[up_start:up_end]
    cleanup_start = INFRA_SOURCE.index("\nvlan_infra_prepare_cleanup() {")
    cleanup_end = INFRA_SOURCE.index("\nvlan_infra_on_exit_tail() {", cleanup_start)
    cleanup_block = INFRA_SOURCE[cleanup_start:cleanup_end]

    for marker in (
        'step "STEP 1 OF 5:',
        'step "STEP 2 OF 5:',
        'step "STEP 3 OF 5:',
        'step "STEP 4 OF 5:',
    ):
        assert marker in deployment_block
    assert "prepare_suite_cleanup" in AGENTLESS_SOURCE
    prepare_call = AGENTLESS_SOURCE.index("vlan_infra_prepare_cleanup")
    assert AGENTLESS_SOURCE.index("prepare_suite_cleanup", prepare_call) > prepare_call
    assert "containerlab deploy" not in cleanup_block
    assert "configure_containerlab_fabric" not in cleanup_block
    assert "helm get values osac" in cleanup_block
    assert "configure_aap_execution_environment" not in cleanup_block
    assert 'step "STEP 5 OF 5: Running' in AGENTLESS_SOURCE
    assert 'IMAGE_SOURCE_COMMIT="$RUNTIME_SOURCE_COMMIT"' in INFRA_SOURCE


def test_cleanup_provider_verifier_resolves_dynamic_state_collections():
    verifier = function_block(
        "verify_suite_cleanup_provider_state", "cleanup_created_virtual_networks"
    )

    assert "deleted_resources" in verifier
    assert "assert_baseline_state_unchanged || return 1" in verifier
    assert '.kind != "VirtualNetwork"' in verifier
    assert '.kind != "Subnet"' in verifier


def test_cleanup_supervisor_verifier_treats_no_such_process_as_absent(tmp_path):
    helper = function_block(
        "supervisor_service_status_is_absent", "verify_suite_cleanup_provider_state"
    )
    script = (
        "set -euo pipefail\n"
        f"{helper}\n"
        "supervisor_service_status_is_absent agentless-dhcp-test "
        '"agentless-dhcp-test: ERROR (no such process)"\n'
        "if supervisor_service_status_is_absent agentless-dhcp-test "
        '"agentless-dhcp-test: STOPPED"; then exit 1; fi\n'
    )
    result = run_bash(tmp_path, script)

    assert result.returncode == 0, result.stderr
    assert "service_file=\"/etc/agentless-net/supervisor.d/${uid}.ini\"" in SOURCE


def test_standalone_subnet_cleanup_offboards_saved_test_bmis_before_removing_clients():
    helper = function_block("cleanup_interrupted_dhcp_clients", "prepare_suite_cleanup")
    cleanup = function_block("prepare_suite_cleanup", "verify_suite_cleanup_provider_state")
    on_exit_start = SOURCE.index("on_exit() {")
    on_exit_end = SOURCE.index("\n}\ntrap on_exit EXIT", on_exit_start) + 2
    on_exit = SOURCE[on_exit_start:on_exit_end]

    assert helper.index("CLEANUP_CLIENTS_COMPLETE=false") < helper.index("offboard_client_from_subnet")
    assert helper.index("offboard_client_from_subnet") < helper.index('docker rm -f "$container"')
    assert '.task == "apply_network_attachment" or .task == "delete_network_attachment"' in helper
    assert '.target.host_name == ("osac-e2e-" + $client)' in helper
    assert '.network_attachment.interface.mac_address' in helper
    assert 'candidate_subnet" == "$subnet_ref"' in helper
    assert 'switch_exec "$CLIENT_SWITCH" bridge -j vlan show dev "$CLIENT_SWITCH_PORT"' in helper
    assert 'index("Egress Untagged") != null' in helper
    assert cleanup.index("CLEANUP_DISCOVERY_COMPLETE=true") < cleanup.index(
        "cleanup_interrupted_dhcp_clients"
    )
    assert '"${CLEANUP_CLIENTS_COMPLETE:-true}" != true' in on_exit


def test_dhcp_lease_uniqueness_is_scoped_to_virtual_network(tmp_path):
    helper_block = function_block("write_agentless_e2e_helpers", "nvue_interface_config")
    source_start = helper_block.index("<<'PY'\n") + len("<<'PY'\n")
    source_end = helper_block.index('\nPY\n    cat >"$DHCP_CLIENT_HOOK"', source_start)
    helper_path = tmp_path / "dhcp_clients.py"
    helper_path.write_text(helper_block[source_start:source_end])

    client_macs = {
        "a1": "02:00:00:00:00:01",
        "b1": "02:00:00:00:00:02",
    }
    dnsmasq_leases = tmp_path / "dnsmasq.leases"
    dnsmasq_leases.write_text(
        "".join(f"0 {mac} 10.250.0.2 {name} *\n" for name, mac in client_macs.items())
    )

    def run_case(virtual_network_ids: dict[str, str]):
        expected_clients = []
        args = [
            sys.executable,
            str(helper_path),
            "assert-client-leases",
            "--expected",
            str(tmp_path / "expected.json"),
            "--dnsmasq-leases",
            str(dnsmasq_leases),
        ]
        for name, mac in client_macs.items():
            lease_path = tmp_path / f"{name}.json"
            lease_path.write_text(
                json.dumps(
                    {
                        "address": "10.250.0.2",
                        "netmask": "255.255.255.0",
                        "router": "10.250.0.1",
                        "mac": mac,
                    }
                )
            )
            expected_clients.append(
                {
                    "name": name,
                    "mac": mac,
                    "subnet": {
                        "uid": f"subnet-{name}",
                        "virtual_network_uid": virtual_network_ids[name],
                        "ipv4_cidr": "10.250.0.0/24",
                        "ipam": {
                            "gateway_ipv4": "10.250.0.1",
                            "physical_ipv4_cidrs": ["10.250.0.0/24"],
                            "lb_vip_ipv4_cidrs": [],
                        },
                    },
                }
            )
            args.extend(["--lease", f"{name}={lease_path}"])
        (tmp_path / "expected.json").write_text(json.dumps({"clients": expected_clients}))
        return subprocess.run(args, capture_output=True, text=True, timeout=5)

    overlapping_networks = run_case({"a1": "vn-a", "b1": "vn-b"})
    assert overlapping_networks.returncode == 0, overlapping_networks.stderr

    same_network = run_case({"a1": "vn-a", "b1": "vn-a"})
    assert same_network.returncode != 0
    assert "duplicate address 10.250.0.2 in VirtualNetwork vn-a" in same_network.stderr


CAAS_RUNNER = REPO_ROOT / "vlan-e2e-caas.sh"
CAAS_VALUES = REPO_ROOT / "tests/e2e/agentless_net/lab/agentless-lab-values.yaml"


def test_caas_lab_overlay_and_runner_agree_on_the_provider_profile() -> None:
    runner = CAAS_RUNNER.read_text()
    values = yaml.safe_load(CAAS_VALUES.read_text())

    assert 'export OSAC_PROFILE="${OSAC_PROFILE:-agentless-lab}"' in runner
    assert "export VLAN_E2E_CAAS_LAB=true" in runner

    networking = values["global"]["networking"]
    assert networking["provisioningEnabled"] is True
    assert networking["fabricManager"] == "agentless_net"
    assert networking["k8sManager"] == ""
    assert networking["agentlessNet"]["transitPoolCidr"] == "100.64.0.0/16"
    assert networking["networkClass"]["addressPlan"] == {"overlay": 0, "fabric": 0.75, "lbVip": 0.25}
    # VMaaS has no Kubernetes manager on this provider-only lab; CaaS and BMaaS
    # stay enabled because CaaS workers are BareMetalInstances.
    assert values["global"]["services"] == {
        "caas": {"enabled": True},
        "vmaas": {"enabled": False},
        "bmaas": {"enabled": True},
    }

    # The overlay and the runner must agree on the provider state file and
    # external interface, or AAP tasks read a different lab state.
    config = values["aap"]["instanceGroups"]["networkFulfillment"]["config"]
    assert config["AGENTLESS_NET_EXTERNAL_INTERFACE"] == "eth2"
    assert config["AGENTLESS_NET_STATE_FILE"] in runner


def test_caas_lab_refuses_to_convert_an_incompatible_release() -> None:
    up_start = INFRA_SOURCE.index("\nvlan_infra_up() {")
    up_end = INFRA_SOURCE.index("\nvlan_infra_prepare_cleanup() {", up_start)
    up_block = INFRA_SOURCE[up_start:up_end]

    assert "refusing to convert it in place" in up_block
    assert ".service.caasEnabled == true" in up_block
    assert "addressPlan.lbVip // 0" in up_block
    assert "-f ${VLAN_E2E_EXTRA_VALUES_FILE}" in up_block
    assert "mode 0600" in up_block


def test_caas_lab_applies_run_scoped_values_to_existing_release() -> None:
    start = INFRA_SOURCE.index("\n    if [[ \"$OSAC_INSTALL_MODE\" == auto")
    end = INFRA_SOURCE.index("\nif [[ \"$OSAC_INSTALL_MODE\" == install", start)
    block = INFRA_SOURCE[start:end]

    assert 'OSAC_INSTALL_MODE" == auto && -z "$VLAN_E2E_EXTRA_VALUES_FILE"' in block
    assert "prepare_upgrade_values" in block
    assert 'upgrade_values_args+=(--values "$VLAN_E2E_EXTRA_VALUES_FILE")' in INFRA_SOURCE


def test_caas_runner_cleans_up_only_through_the_run_journal() -> None:
    runner = CAAS_RUNNER.read_text()

    assert "caas_journal_load" in runner
    assert '[[ "$CAAS_PREFIX" == "${CAAS_PREFIX_BASE}-"* ]]' in runner
    assert "caas_cli delete cluster" in runner
    assert "--catalog-item" in runner
    assert "--node-set" in runner
    # The Cluster relies on tenant default networking instead of an explicit
    # attachment, which matches the CaaS CI defaulting path.
    assert "--network-attachment" not in runner
    assert "caas_assert_cluster_template" in runner
    assert "osac.private.v1.ClusterCatalogItems/Create" in runner
    assert "osac.private.v1.ClusterCatalogItems/Delete" in runner
    assert "status.workers[]?.instance.id" in runner
    assert "ClusterAvailable" in runner
    assert "WorkersReady" in runner
    assert "caas_assert_dns_configuration" in runner
    # The runner never creates its own networking resources.
    for forbidden in (
        "caas_cli create virtualnetwork",
        "caas_cli create subnet",
        "caas_cli create externalip",
        "caas_cli create natgateway",
        "caas_cli create externalipattachment",
    ):
        assert forbidden not in runner


def test_caas_runner_proves_public_dns_and_tls_without_local_overrides() -> None:
    runner = CAAS_RUNNER.read_text()

    assert "/etc/hosts" not in runner
    assert "--no-check-certificate" not in runner
    assert "insecure-skip-tls-verify=true" not in runner
    external = runner[
        runner.index("caas_assert_external_paths() {") : runner.index("# --- Deletion and cleanup")
    ]
    assert "caas_wait_for_public_dns" in external
    assert "caas_probe_https_verified" in external
    probe = runner[
        runner.index("caas_probe_https_verified() {") : runner.index("caas_fetch_ingress_ca() {")
    ]
    assert "ssl.create_default_context(cafile=ca_file)" in probe
    assert "urllib.request.urlopen" in probe
    assert "caas_assert_dns_withdrawn" in runner
    assert "caas-ingress-ca.pem" in runner


def run_caas_library(script: str, env: dict[str, str] | None = None):
    environment = os.environ.copy()
    environment.update(env or {})
    prefix = (
        "set -euo pipefail\nexport VLAN_E2E_CAAS_LIBRARY=true\n"
        f"source {shlex.quote(str(CAAS_RUNNER))}\n"
    )
    if environment.get("TEMP_DIR"):
        prefix += f"TEMP_DIR={shlex.quote(environment['TEMP_DIR'])}\n"
    return subprocess.run(
        ["bash", "-c", prefix + script],
        check=False,
        capture_output=True,
        text=True,
        env=environment,
        timeout=10,
    )


def test_caas_cleanup_requests_power_off_for_prepared_host(tmp_path):
    state = tmp_path / "hosts.json"
    state.write_text(json.dumps({"hosts": [{"name": "virtual-bmh-test"}]}))
    calls = tmp_path / "oc-calls"
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    fake_oc = bin_dir / "oc"
    fake_oc.write_text("#!/bin/sh\nprintf '%s\\n' \"$*\" >>\"$OC_CALLS\"\n")
    fake_oc.chmod(0o755)
    result = run_caas_library(
        "caas_release_prepared_host_power\n",
        {
            "TEMP_DIR": str(tmp_path),
            "BMAAS_HOST_STATE_FILE": str(state),
            "OC_CALLS": str(calls),
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
        },
    )
    assert result.returncode == 0, result.stderr
    call = calls.read_text().strip()
    assert call.startswith("patch baremetalhost virtual-bmh-test -n host-inventory ")
    assert "--type=merge" in call
    assert '{"spec":{"online":false}}' in call


def test_caas_cleanup_preserves_the_shared_lab_probe_link(tmp_path):
    run_dir = tmp_path / "run"
    run_dir.mkdir()
    (run_dir / "agentless-caas.json").write_text(
        json.dumps(
            {
                "run_label": "test",
                "prefix": "agentless-caas-test",
                "cleaned": False,
            }
        )
    )
    events = tmp_path / "events"
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    docker = bin_dir / "docker"
    docker.write_text("#!/bin/sh\nprintf 'docker %s\\n' \"$*\" >> \"$EVENTS\"\nexit 0\n")
    docker.chmod(0o755)
    result = run_caas_library(
        """
caas_journal_load() { return 0; }
caas_cleanup_resources() { printf 'cleanup\n' >> "$EVENTS"; return 0; }
caas_probe_node() {
    printf 'node %s\n' "$*" >> "$EVENTS"
    case "$*" in
        *"ip -o -4 addr show dev eth2"*) printf '192.0.2.1/30\n' ;;
    esac
    return 0
}
caas_probe_client() {
    printf 'client %s\n' "$*" >> "$EVENTS"
    case "$*" in
        *"ip route show"*) printf '198.18.0.0/24 via 192.0.2.1 dev eth1\n' ;;
        *"ip -o -4 addr show dev eth1"*) printf '192.0.2.2/30\n' ;;
    esac
    return 0
}
run_caas_cleanup
""",
        {
            "TEMP_DIR": str(tmp_path),
            "VLAN_E2E_RUN_DIR": str(run_dir),
            "EVENTS": str(events),
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "CAAS_PREFIX": "agentless-caas-test",
            "CAAS_POOL_CIDR": "198.18.0.0/24",
            "CAAS_PROBE_NODE_ADDRESS": "192.0.2.1",
            "CAAS_PROBE_CLIENT_ADDRESS": "192.0.2.2",
            "CAAS_PROBE_UPLINK_INTERFACE": "eth2",
            "CAAS_PROBE_CLIENT_INTERFACE": "eth1",
            "CAAS_PROBE_LINK_CIDR_SUFFIX": "30",
            "CONTAINERLAB_NET_NODE": "net-node",
            "CONTAINERLAB_UPSTREAM_ROUTER": "upstream-router",
        },
    )
    assert result.returncode == 0, result.stderr
    assert events.read_text().splitlines() == ["cleanup"]


def test_caas_runner_loads_route53_credentials_from_file_without_leaking(tmp_path):
    credentials = tmp_path / "secrets"
    credentials.write_text(
        "# local test fixture\nexport ROUTE53_AWS_ACCESS_KEY_ID='FILE_ACCESS'\n"
        'ROUTE53_AWS_SECRET_ACCESS_KEY="FILE_SECRET"\nEC2_AWS_ACCESS_KEY_ID=\n'
    )
    credentials.chmod(0o600)
    result = run_caas_library(
        'caas_load_dns_credentials\n'
        'if [[ "$CAAS_AWS_ACCESS_KEY_ID" == "$EXPECTED_ACCESS" '
        '&& "$CAAS_AWS_SECRET_ACCESS_KEY" == "$EXPECTED_SECRET" ]]; then\n'
        '    printf "MAPPED\\n"\nfi\n',
        {
            "CAAS_DNS_CREDENTIALS_FILE": str(credentials),
            "TEMP_DIR": str(tmp_path),
            "EXPECTED_ACCESS": "FILE_ACCESS",
            "EXPECTED_SECRET": "FILE_SECRET",
            "CAAS_AWS_ACCESS_KEY_ID": "",
            "CAAS_AWS_SECRET_ACCESS_KEY": "",
        },
    )
    assert result.returncode == 0, result.stderr
    assert "MAPPED" in result.stdout
    for value in ("FILE_ACCESS", "FILE_SECRET"):
        assert value not in result.stdout
        assert value not in result.stderr


def test_caas_runner_prefers_explicit_credentials_over_file(tmp_path):
    result = run_caas_library(
        'caas_load_dns_credentials\n'
        'if [[ "$CAAS_AWS_ACCESS_KEY_ID" == "ENV_ACCESS" '
        '&& "$CAAS_AWS_SECRET_ACCESS_KEY" == "ENV_SECRET" ]]; then\n'
        '    printf "MAPPED\\n"\nfi\n',
        {
            "CAAS_DNS_CREDENTIALS_FILE": str(tmp_path / "missing"),
            "TEMP_DIR": str(tmp_path),
            "CAAS_AWS_ACCESS_KEY_ID": "ENV_ACCESS",
            "CAAS_AWS_SECRET_ACCESS_KEY": "ENV_SECRET",
        },
    )
    assert result.returncode == 0, result.stderr
    assert "MAPPED" in result.stdout


def test_caas_runner_rejects_partial_or_unsafe_credentials(tmp_path):
    credentials = tmp_path / "secrets"
    credentials.write_text(
        "ROUTE53_AWS_ACCESS_KEY_ID=FILE_ACCESS\n"
        "ROUTE53_AWS_SECRET_ACCESS_KEY=FILE_SECRET\n"
    )
    credentials.chmod(0o600)
    partial = run_caas_library(
        "caas_load_dns_credentials",
        {
            "CAAS_DNS_CREDENTIALS_FILE": str(credentials),
            "TEMP_DIR": str(tmp_path),
            "CAAS_AWS_ACCESS_KEY_ID": "ONLY_ONE",
            "CAAS_AWS_SECRET_ACCESS_KEY": "",
        },
    )
    assert partial.returncode != 0
    assert "both CAAS_AWS_ACCESS_KEY_ID and CAAS_AWS_SECRET_ACCESS_KEY" in partial.stderr
    assert "ONLY_ONE" not in partial.stderr

    credentials.chmod(0o644)
    unsafe = run_caas_library(
        "caas_load_dns_credentials",
        {
            "CAAS_DNS_CREDENTIALS_FILE": str(credentials),
            "TEMP_DIR": str(tmp_path),
            "CAAS_AWS_ACCESS_KEY_ID": "",
            "CAAS_AWS_SECRET_ACCESS_KEY": "",
        },
    )
    assert unsafe.returncode != 0
    assert "mode 0600" in unsafe.stderr
    assert "FILE_ACCESS" not in unsafe.stderr
    assert "FILE_SECRET" not in unsafe.stderr


@pytest.mark.parametrize(
    ("contents", "expected"),
    [
        ("ROUTE53_AWS_ACCESS_KEY_ID=ONE\n", "missing or empty"),
        (
            "ROUTE53_AWS_ACCESS_KEY_ID=ONE\n"
            "ROUTE53_AWS_ACCESS_KEY_ID=TWO\n"
            "ROUTE53_AWS_SECRET_ACCESS_KEY=TOPSECRETVALUE\n",
            "duplicate",
        ),
    ],
)
def test_caas_runner_rejects_incomplete_or_duplicate_credentials(tmp_path, contents, expected):
    credentials = tmp_path / "secrets"
    credentials.write_text(contents)
    credentials.chmod(0o600)
    result = run_caas_library(
        "caas_load_dns_credentials",
        {
            "CAAS_DNS_CREDENTIALS_FILE": str(credentials),
            "TEMP_DIR": str(tmp_path),
            "CAAS_AWS_ACCESS_KEY_ID": "",
            "CAAS_AWS_SECRET_ACCESS_KEY": "",
        },
    )
    assert result.returncode != 0
    assert expected in result.stderr
    assert "TOPSECRETVALUE" not in result.stderr
    assert "TOPSECRETVALUE" not in result.stdout


def test_caas_runner_validates_zone_base_domain_and_template(tmp_path):
    base_env = {
        "TEMP_DIR": str(tmp_path),
        "CAAS_AWS_ACCESS_KEY_ID": "id",
        "CAAS_AWS_SECRET_ACCESS_KEY": "secret",
    }
    valid = run_caas_library(
        "caas_validate_inputs\nprintf 'ZONE=%s BASE=%s TEMPLATE=%s\\n' "
        '"$CAAS_DNS_ZONE" "$CAAS_BASE_DOMAIN" "$CAAS_CLUSTER_TEMPLATE"\n',
        {
            **base_env,
            "CAAS_DNS_ZONE": "example.test.",
            "CAAS_BASE_DOMAIN": "clusters.example.test.",
        },
    )
    assert valid.returncode == 0, valid.stderr
    assert "ZONE=example.test BASE=clusters.example.test TEMPLATE=ocp-small" in valid.stdout

    default_base = run_caas_library(
        "caas_validate_inputs\nprintf 'BASE=%s\\n' \"$CAAS_BASE_DOMAIN\"\n",
        {**base_env, "CAAS_DNS_ZONE": "zones.example.test"},
    )
    assert default_base.returncode == 0, default_base.stderr
    assert "BASE=zones.example.test" in default_base.stdout

    invalid = run_caas_library(
        "caas_validate_inputs",
        {
            **base_env,
            "CAAS_DNS_ZONE": "example.test",
            "CAAS_BASE_DOMAIN": "not-example.test",
        },
    )
    assert invalid.returncode != 0
    assert "must equal CAAS_DNS_ZONE or be a subdomain" in invalid.stderr

    role_name = run_caas_library(
        "caas_validate_inputs",
        {**base_env, "CAAS_CLUSTER_TEMPLATE": "osac.templates.ocp_small"},
    )
    assert role_name.returncode != 0
    assert "published ClusterTemplate" in role_name.stderr


def test_caas_runner_waits_for_current_cluster_order_conditions(tmp_path):
    fixture = tmp_path / "clusterorder.json"
    fixture.write_text(
        json.dumps(
            {
                "metadata": {"name": "order-test"},
                "status": {
                    "conditions": [
                        {"type": "ClusterAvailable", "status": "True"},
                        {"type": "ManagementPublicationReady", "status": "True"},
                        {"type": "WorkersReady", "status": "True"},
                        {"type": "EndpointsReady", "status": "True"},
                    ]
                },
            }
        )
    )
    ready = run_caas_library(
        """
caas_cluster_order_json() { cat "$FIXTURE"; }
CAAS_ENDPOINT_WAIT_ATTEMPTS=1
CAAS_ENDPOINT_WAIT_DELAY=0
caas_wait_for_conditions
printf 'READY %s\\n' "$CAAS_CO_NAME"
""",
        {"TEMP_DIR": str(tmp_path), "FIXTURE": str(fixture)},
    )
    assert ready.returncode == 0, ready.stderr
    assert "READY order-test" in ready.stdout

    fixture.write_text(
        json.dumps(
            {
                "metadata": {"name": "order-test"},
                "status": {
                    "conditions": [
                        {"type": "ClusterAvailable", "status": "True"},
                        {"type": "ManagementPublicationReady", "status": "True"},
                        {"type": "WorkersReady", "status": "False"},
                        {"type": "EndpointsReady", "status": "True"},
                    ]
                },
            }
        )
    )
    pending = run_caas_library(
        """
caas_cluster_order_json() { cat "$FIXTURE"; }
CAAS_ENDPOINT_WAIT_ATTEMPTS=1
CAAS_ENDPOINT_WAIT_DELAY=0
caas_wait_for_conditions
""",
        {"TEMP_DIR": str(tmp_path), "FIXTURE": str(fixture)},
    )
    assert pending.returncode != 0
    assert "ClusterAvailable, ManagementPublicationReady, WorkersReady, and EndpointsReady" in pending.stderr


def test_caas_runner_finds_the_worker_bmi_from_cluster_order_status(tmp_path):
    result = run_caas_library(
        """
caas_cluster_order_json() {
    printf '{"status":{"workers":[{"instance":{"id":"bmi-1"}}]}}'
}
caas_cli() {
    printf '{"id":"bmi-1","status":{"state":"BARE_METAL_INSTANCE_STATE_RUNNING","network_attachment_statuses":[{"interface":"data-0","ip_address":"10.200.0.2"}]}}'
}
CAAS_CO_NAME=order-test
caas_worker_json
""",
        {"TEMP_DIR": str(tmp_path)},
    )
    assert result.returncode == 0, result.stderr
    workers = json.loads(result.stdout)
    assert workers[0]["id"] == "bmi-1"
    assert workers[0]["status"]["network_attachment_statuses"][0]["ip_address"] == "10.200.0.2"


def test_caas_runner_derives_endpoint_and_dns_identities(tmp_path):
    result = run_caas_library(
        """
caas_journal_write() { :; }
caas_cluster_order_json() {
    printf '{"status":{"apiEndpoint":"192.168.184.240","apiURL":"https://api.hc-1.clusters.example.test:6443","apiDNSHostedClusterName":"hc-1","ingressDNSHostedClusterName":"hc-1","ingressDNSBaseDomain":"clusters.example.test"}}'
}
caas_automatic_external_ip() {
    if [[ "$1" == api ]]; then
        printf '{"status":{"address":"198.18.0.2"}}'
    else
        printf '{"status":{"address":"198.18.0.3"}}'
    fi
}
CAAS_BASE_DOMAIN=clusters.example.test
caas_assert_endpoints >/dev/null
printf '%s|%s|%s|%s|%s|%s|%s\\n' \
    "$CAAS_API_HOST" "$CAAS_API_PORT" "$CAAS_API_IP" "$CAAS_API_INT_HOST" \
    "$CAAS_INGRESS_IP" "$CAAS_INGRESS_WILDCARD" "$CAAS_CO_NAME"
""",
        {"TEMP_DIR": str(tmp_path), "CAAS_CO_NAME": "order-test"},
    )
    assert result.returncode == 0, result.stderr
    assert (
        "api.hc-1.clusters.example.test|6443|198.18.0.2|api-int.hc-1.clusters.example.test|"
        "198.18.0.3|*.apps.hc-1.clusters.example.test|order-test"
    ) in result.stdout


def test_caas_runner_derives_the_hosted_control_plane_namespace(tmp_path):
    resolved = run_caas_library(
        """
caas_cluster_order_json() {
    printf '{"status":{"clusterReference":{"namespace":"osac-caas-ci-order-test","hostedClusterName":"order-test"}}}'
}
caas_hcp_namespace
""",
        {"TEMP_DIR": str(tmp_path)},
    )
    assert resolved.returncode == 0, resolved.stderr
    assert resolved.stdout.strip() == "osac-caas-ci-order-test-order-test"

    missing = run_caas_library(
        """
caas_cluster_order_json() {
    printf '{"status":{"clusterReference":{"namespace":"osac-caas-ci-order-test"}}}'
}
caas_hcp_namespace
""",
        {"TEMP_DIR": str(tmp_path)},
    )
    assert missing.returncode != 0


def test_caas_runner_requires_exact_dns_answers(tmp_path):
    output = run_caas_library(
        """
dig() {
    case "$*" in
        *" A api.example.test"*) printf '198.18.0.20\\n198.18.0.10\\n198.18.0.10\\n' ;;
    esac
}
caas_probe_resolve api.example.test
""",
        {"TEMP_DIR": str(tmp_path)},
    )
    assert output.returncode == 0, output.stderr
    assert output.stdout.splitlines() == ["198.18.0.10", "198.18.0.20"]

    exact = run_caas_library(
        """
caas_probe_resolve() { printf '198.18.0.10\\n'; }
CAAS_ENDPOINT_WAIT_ATTEMPTS=1
CAAS_ENDPOINT_WAIT_DELAY=0
caas_wait_for_public_dns api.example.test 198.18.0.10
""",
        {"TEMP_DIR": str(tmp_path)},
    )
    assert exact.returncode == 0, exact.stderr
    assert "resolves api.example.test to 198.18.0.10" in exact.stdout

    extra = run_caas_library(
        """
caas_probe_resolve() { printf '198.18.0.10\\n198.18.0.20\\n'; }
CAAS_ENDPOINT_WAIT_ATTEMPTS=1
CAAS_ENDPOINT_WAIT_DELAY=0
caas_wait_for_public_dns api.example.test 198.18.0.10
""",
        {"TEMP_DIR": str(tmp_path)},
    )
    assert extra.returncode != 0
    assert "exclusively" in extra.stderr


@pytest.mark.parametrize(
    ("response", "expected"),
    [
        (
            ";; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 1\n"
            ";; flags: qr aa; QUERY: 1, ANSWER: 0, AUTHORITY: 1, ADDITIONAL: 0\n",
            "ABSENT",
        ),
        (
            ";; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n"
            ";; flags: qr aa; QUERY: 1, ANSWER: 0, AUTHORITY: 0, ADDITIONAL: 0\n",
            "ABSENT",
        ),
        (
            ";; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n"
            ";; flags: qr aa; QUERY: 1, ANSWER: 1, AUTHORITY: 0, ADDITIONAL: 0\n\n"
            ";; ANSWER SECTION:\napi.example.test. 60 IN A 198.18.0.10\n\n",
            "NOT_ABSENT",
        ),
        (
            ";; ->>HEADER<<- opcode: QUERY, status: SERVFAIL, id: 1\n"
            ";; flags: qr aa; QUERY: 1, ANSWER: 0, AUTHORITY: 0, ADDITIONAL: 0\n",
            "NOT_ABSENT",
        ),
        (
            ";; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 1\n"
            ";; flags: qr rd; QUERY: 1, ANSWER: 0, AUTHORITY: 0, ADDITIONAL: 0\n",
            "NOT_ABSENT",
        ),
    ],
)
def test_caas_runner_distinguishes_authoritative_absence_from_query_failure(
    tmp_path, response, expected
):
    response_file = tmp_path / "dig-response.txt"
    response_file.write_text(response)
    result = run_caas_library(
        """
dig() { cat "$DIG_RESPONSE_FILE"; }
if caas_authoritative_dns_absent ns.example.test api.example.test; then
    printf 'ABSENT\\n'
else
    printf 'NOT_ABSENT\\n'
fi
""",
        {"DIG_RESPONSE_FILE": str(response_file), "TEMP_DIR": str(tmp_path)},
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == expected


def test_caas_runner_rejects_dns_withdrawal_on_query_failure(tmp_path):
    result = run_caas_library(
        """
dig() { return 1; }
CAAS_DNS_ZONE=example.test
CAAS_API_HOST=api.hc.example.test
CAAS_API_INT_HOST=api-int.hc.example.test
CAAS_INGRESS_WILDCARD='*.apps.hc.example.test'
CAAS_ENDPOINT_WAIT_ATTEMPTS=1
CAAS_ENDPOINT_WAIT_DELAY=0
if caas_assert_dns_withdrawn; then
    printf 'WITHDRAWN\\n'
else
    printf 'FAILED\\n'
fi
""",
        {"TEMP_DIR": str(tmp_path)},
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == "FAILED"


def test_caas_runner_journals_dns_identities_and_loads_older_journals(tmp_path):
    journal_dir = tmp_path / "run"
    journal_dir.mkdir()
    env = {
        "TEMP_DIR": str(tmp_path),
        "VLAN_E2E_RUN_DIR": str(journal_dir),
        "OSAC_CAAS_RUN_ID": "dns-journal",
        "OSAC_CAAS_RUN_LABEL": "dnsjournal",
    }
    written = run_caas_library(
        """
CAAS_API_HOST=api.hc.example.test
CAAS_API_INT_HOST=api-int.hc.example.test
CAAS_INGRESS_WILDCARD='*.apps.hc.example.test'
CAAS_DNS_ZONE=example.test
CAAS_API_PORT=6443
CAAS_API_IP=198.18.0.10
CAAS_INGRESS_IP=198.18.0.11
CAAS_ROUTE_HOST=web.apps.hc.example.test
caas_journal_write
""",
        env,
    )
    assert written.returncode == 0, written.stderr
    journal = journal_dir / "dns-journal.json"
    data = json.loads(journal.read_text())
    assert data["dns"]["zone"] == "example.test"
    assert data["endpoints"]["api_int_host"] == "api-int.hc.example.test"
    assert data["endpoints"]["ingress_wildcard"] == "*.apps.hc.example.test"

    withdrawn = run_caas_library(
        f"""
dig() {{
    case "$*" in
        *" NS "*) printf 'ns1.example.test.\\nns2.example.test.\\n' ;;
        *) printf ';; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 1\\n;; flags: qr aa; QUERY: 1, ANSWER: 0\\n' ;;
    esac
}}
caas_journal_load {shlex.quote(str(journal))}
CAAS_ENDPOINT_WAIT_ATTEMPTS=1
CAAS_ENDPOINT_WAIT_DELAY=0
printf 'ZONE=%s WILDCARD=%s\\n' "$CAAS_DNS_ZONE" "$CAAS_INGRESS_WILDCARD"
caas_assert_dns_withdrawn
printf 'WITHDRAWN\\n'
""",
        {"TEMP_DIR": str(tmp_path), "VLAN_E2E_RUN_DIR": str(journal_dir)},
    )
    assert withdrawn.returncode == 0, withdrawn.stderr
    assert "ZONE=example.test WILDCARD=*.apps.hc.example.test" in withdrawn.stdout
    assert "WITHDRAWN" in withdrawn.stdout

    legacy = tmp_path / "legacy.json"
    legacy.write_text(
        json.dumps(
            {
                "prefix": "agentless-caas-old",
                "run_label": "old",
                "tenant": "osac-caas-ci",
                "namespace": "osac-caas-ci",
                "inputs": {"catalog_item": {}},
                "cluster": {},
                "guest": {},
                "worker": {},
                "endpoints": {"api_host": "api.old.example.test"},
                "external_ip_pool": {},
                "cleaned": False,
                "cleanup_errors": [],
            }
        )
    )
    loaded = run_caas_library(
        f"""
caas_journal_load {shlex.quote(str(legacy))}
printf 'API=%s ZONE=%s INT=%s WILDCARD=%s\\n' \
    "$CAAS_API_HOST" "$CAAS_DNS_ZONE" "$CAAS_API_INT_HOST" "$CAAS_INGRESS_WILDCARD"
""",
        {"TEMP_DIR": str(tmp_path)},
    )
    assert loaded.returncode == 0, loaded.stderr
    assert "API=api.old.example.test ZONE= INT= WILDCARD=" in loaded.stdout


def test_caas_runner_sanitizes_evidence_to_allowlisted_fields(tmp_path):
    run_dir = tmp_path / "run"
    run_dir.mkdir()
    result = run_caas_library(
        """
caas_cluster_json() {
    printf '[{"id":"cluster-1","metadata":{"name":"c1","tenant":"t1","annotations":{"secret":"FULL_PAYLOAD_MARKER"}},"spec":{"pullSecret":"FULL_PAYLOAD_MARKER"},"status":{"state":"CLUSTER_STATE_READY","api_url":"https://api.example.test:6443","conditions":[{"type":"Ready","status":"True","reason":"AsExpected","message":"FULL_PAYLOAD_MARKER"}]}}]'
}
caas_cluster_order_json() {
    printf '{"metadata":{"name":"order-1","annotations":{"secret":"FULL_PAYLOAD_MARKER"}},"spec":{"pullSecret":"FULL_PAYLOAD_MARKER"},"status":{"phase":"Ready","apiEndpoint":"192.168.184.240","apiURL":"https://api.example.test:6443","clusterReference":{"namespace":"ns","hostedClusterName":"hc"},"conditions":[{"type":"EndpointsReady","status":"True","reason":"AsExpected","message":"FULL_PAYLOAD_MARKER"}],"workers":[{"name":"w1","nodeSet":"workers","kind":"BareMetalInstance","phase":"Ready","instance":{"id":"bmi-1"},"agent":{"name":"agent-1"}}]}}'
}
caas_worker_json() {
    printf '[{"id":"bmi-1","metadata":{"name":"bmi-cr","tenant":"t1","annotations":{"secret":"FULL_PAYLOAD_MARKER"}},"spec":{"sshKey":{"id":"FULL_PAYLOAD_MARKER"}},"status":{"state":"BARE_METAL_INSTANCE_STATE_RUNNING","network_attachment_statuses":[{"interface":"data-0","subnet_ref":"subnet-1","ip_address":"10.200.0.2","primary":true}]}}]'
}
CAAS_CLUSTER_ID=cluster-1
CAAS_CO_NAME=order-1
CAAS_SUBNET_ID=subnet-1
CAAS_SUBNET_CIDR=10.200.0.0/20
CAAS_POOL_CIDR=198.18.0.0/24
CAAS_DNS_ZONE=example.test
CAAS_API_HOST=api.example.test
CAAS_API_INT_HOST=api-int.example.test
CAAS_API_PORT=6443
CAAS_API_IP=198.18.0.2
CAAS_INGRESS_IP=198.18.0.3
CAAS_INGRESS_WILDCARD='*.apps.example.test'
CAAS_ROUTE_HOST=web.apps.example.test
CAAS_WORKER_BMI_ID=bmi-1
CAAS_WORKER_IP=10.200.0.2
caas_write_evidence passed
""",
        {"TEMP_DIR": str(tmp_path), "VLAN_E2E_RUN_DIR": str(run_dir)},
    )
    assert result.returncode == 0, result.stderr
    evidence = (run_dir / "caas.json").read_text()
    assert "FULL_PAYLOAD_MARKER" not in evidence
    data = json.loads(evidence)
    assert data["status"] == "passed"
    assert data["endpoints"]["api_host"] == "api.example.test"
    assert data["cluster"][0]["state"] == "CLUSTER_STATE_READY"
    assert data["cluster_order"]["workers"][0]["instance_id"] == "bmi-1"
    assert data["workers"][0]["network_attachments"][0]["ip_address"] == "10.200.0.2"


def test_caas_guest_route_host_fits_a_maximum_run_prefix(tmp_path):
    manifest = tmp_path / "manifest.yaml"
    result = run_caas_library(
        """
caas_journal_write() { return 0; }
info() { :; }
caas_guest() {
  case "$*" in
    "get namespace "*)
      return 1
      ;;
    "create namespace "*)
      return 0
      ;;
    "apply -f -")
      cat > "$MANIFEST"
      return 0
      ;;
    *"rollout status "*)
      return 0
      ;;
    *"get route web "*)
      printf 'web-%s-app.%s\n' "$CAAS_PREFIX" "$ROUTE_DOMAIN"
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}
caas_create_guest_route
printf 'route=%s\n' "$CAAS_ROUTE_HOST"
printf 'namespace=%s\n' "$CAAS_GUEST_NAMESPACE"
""",
        {
            "TEMP_DIR": str(tmp_path),
            "MANIFEST": str(manifest),
            "ROUTE_DOMAIN": "apps.order-12345678901234.ecoeng-osac-ci.devcluster.openshift.com",
            "OSAC_CAAS_RUN_LABEL": "a" * 21,
            "CAAS_APP_IMAGE": "busybox:1.36.1",
        },
    )
    assert result.returncode == 0, result.stderr
    route = result.stdout.splitlines()[0].removeprefix("route=")
    assert len(route.split(".", 1)[0]) <= 63, route
    assert route.startswith("web-agentless-caas-" + "a" * 21 + "-app.")
    text = manifest.read_text()
    assert "kind: Route" in text
    assert "  name: web\n" in text
    assert "  namespace: agentless-caas-" + "a" * 21 + "-app\n" in text


def test_caas_ingress_ca_uses_the_guest_cluster_root_ca(tmp_path):
    api_ca = tmp_path / "api-ca.pem"
    api_ca.write_text("guest-cluster-root-ca\n")
    result = run_caas_library(
        """
CAAS_API_CA_FILE="$API_CA"
caas_guest() {
  echo "unexpected guest CA lookup" >&2
  return 1
}
if caas_fetch_ingress_ca; then
  printf 'path=%s\n' "$CAAS_INGRESS_CA_FILE"
else
  exit 1
fi
""",
        {
            "TEMP_DIR": str(tmp_path),
            "API_CA": str(api_ca),
        },
    )
    assert result.returncode == 0, result.stderr
    ingress_ca = tmp_path / "caas-ingress-ca.pem"
    assert result.stdout.strip() == f"path={ingress_ca}"
    assert ingress_ca.read_text() == api_ca.read_text()
    assert (ingress_ca.stat().st_mode & 0o777) == 0o600



def test_caas_runner_keeps_worker_networking_under_production_control() -> None:
    runner = CAAS_RUNNER.read_text()

    for forbidden in (
        "caas_prepare_worker_network",
        "caas_worker_netns",
        "caas_worker_ssh",
        "/etc/ovnk/default_bridge",
        "nodeip-configuration",
    ):
        assert forbidden not in runner


def test_fabric_lab_inventory_separates_the_hub_default_vlan_port(tmp_path) -> None:
    inventory = yaml.safe_load(
        (REPO_ROOT / "tests/e2e/agentless_net/lab/inventory.yml").read_text()
    )
    all_vars = inventory["all"]["vars"]
    assert all_vars["agentless_net_fabric_default_ports"] == {
        "clab-agentless-net-lab-leaf-1": ["swp4"]
    }
    switches = inventory["all"]["children"]["switches"]["hosts"]
    assert switches["clab-agentless-net-lab-leaf-1"]["trunk_ports"] == ["swp1", "swp3"]
    assert switches["clab-agentless-net-lab-leaf-2"]["trunk_ports"] == ["swp1"]
    playbook = (
        REPO_ROOT / "tests/e2e/agentless_net/lab/configure_network.yml"
    ).read_text()
    assert "tasks_from: conf_access_port" in playbook
    assert "agentless_net_fabric_default_ports" in playbook

    result, output_path, manifest_path = render_provider_inventory(
        tmp_path,
        REPO_ROOT / "tests/e2e/agentless_net/lab/inventory.yml",
    )
    assert result.returncode == 0, result.stderr
    rendered = yaml.safe_load(output_path.read_text())
    assert rendered["all"]["vars"]["agentless_net_fabric_default_ports"] == {
        "clab-agentless-net-lab-leaf-1": ["swp4"]
    }
    manifest = json.loads(manifest_path.read_text())
    trunk_ports = {
        switch["name"]: set(switch["trunk_ports"]) for switch in manifest["switches"]
    }
    assert "swp4" not in trunk_ports["clab-agentless-net-lab-leaf-1"]


def test_provider_inventory_rejects_fabric_default_port_overlaps(tmp_path) -> None:
    source = yaml.safe_load(
        (REPO_ROOT / "tests/e2e/agentless_net/lab/inventory.yml").read_text()
    )
    source["all"]["vars"]["agentless_net_fabric_default_ports"] = {
        "clab-agentless-net-lab-leaf-1": ["swp3"]
    }
    inventory = tmp_path / "trunk-overlap.yml"
    inventory.write_text(yaml.safe_dump(source, sort_keys=False))
    result, _, _ = render_provider_inventory(tmp_path, inventory)
    assert result.returncode != 0
    assert "must not overlap declared Subnet trunks" in result.stderr

    source["all"]["vars"]["agentless_net_fabric_default_ports"] = {
        "clab-agentless-net-lab-leaf-1": ["swp5"]
    }
    inventory.write_text(yaml.safe_dump(source, sort_keys=False))
    result, _, _ = render_provider_inventory(tmp_path, inventory)
    assert result.returncode != 0
    assert "must not be assigned more than once" in result.stderr


def test_resolve_fabric_network_rejects_management_overlap_and_foreign_bridge(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    ip_script = bin_dir / "ip"
    ip_script.write_text(
        "#!/bin/sh\n"
        'case "$*" in\n'
        '  "link show br-osac-fabric") exit "${BRIDGE_EXISTS:-1}" ;;\n'
        '  "-o -4 addr show dev br-osac-fabric") printf "%s" "${BRIDGE_ADDRS:-}" ;;\n'
        '  "link show leaf1-swp4") [ "${LEAF_EXISTS:-1}" = 0 ] && exit 1; printf "2: leaf1-swp4@if3: <BROADCAST,MULTICAST,UP> mtu 1500\\n" ;;\n'
        '  "-o link show leaf1-swp4") printf "2: leaf1-swp4@if3: <BROADCAST,MULTICAST,UP> mtu 1500 master br-osac-fabric state forwarding\\n" ;;\n'
        "  *) exit 0 ;;\n"
        "esac\n"
    )
    ip_script.chmod(0o755)
    cat_script = bin_dir / "cat"
    cat_script.write_text(
        "#!/bin/sh\n"
        'case "$*" in\n'
        "  *ifalias*) printf '%s' \"${BRIDGE_OWNER:-}\" ;;\n"
        "  *) /usr/bin/cat \"$@\" ;;\n"
        "esac\n"
    )
    cat_script.chmod(0o755)
    virsh_script = bin_dir / "virsh"
    virsh_script.write_text(
        "#!/bin/sh\n"
        'case "$*" in\n'
        '  dominfo*) exit 0 ;;\n'
        '  domiflist*) exit 0 ;;\n'
        "  *) exit 0 ;;\n"
        "esac\n"
    )
    virsh_script.chmod(0o755)
    helper = function_block("resolve_fabric_network", "hub_node_exec")
    script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
MGMT_BRIDGE=br-agentles
MGMT_CIDR=192.168.162.0/24
HUB_PRIMARY_BRIDGE=br-agentles
HUB_PRIMARY_CIDR=192.168.162.0/24
MGMT_VM_NAME=hub-vm
FABRIC_BRIDGE=br-osac-fabric
FABRIC_BRIDGE_OWNER_ALIAS=osac-agentless-fabric
FABRIC_HUB_HOST_LINK=leaf1-swp4
HUB_HOST_ADDRESS=192.168.162.2
FABRIC_SUBNET="$FABRIC_SUBNET"
FABRIC_NETNODE_ADDRESS=192.168.184.2
FABRIC_HUB_ADDRESS=192.168.184.10
FABRIC_DNS_SERVER=192.168.184.2
{helper}
resolve_fabric_network
"""
    environment = {
        "PATH": f"{bin_dir}:{os.environ['PATH']}",
        "FABRIC_SUBNET": "192.168.162.0/24",
    }
    result = run_bash(tmp_path, script, environment)
    assert result.returncode != 0
    assert "outside the administration subnet" in result.stderr

    environment = {
        "PATH": f"{bin_dir}:{os.environ['PATH']}",
        "FABRIC_SUBNET": "192.168.184.0/24",
        "BRIDGE_EXISTS": "0",
        "BRIDGE_ADDRS": "",
        "BRIDGE_OWNER": "another-owner",
    }
    result = run_bash(tmp_path, script, environment)
    assert result.returncode != 0
    assert "belongs to another owner" in result.stderr

    environment["BRIDGE_OWNER"] = "osac-agentless-fabric"
    result = run_bash(tmp_path, script, environment)
    assert result.returncode == 0, result.stderr

    environment["BRIDGE_ADDRS"] = "4: br-osac-fabric    inet 192.168.184.1/24 scope global br-osac-fabric\n"
    result = run_bash(tmp_path, script, environment)
    assert result.returncode != 0
    assert "unexpected IPv4 address" in result.stderr

    environment["BRIDGE_ADDRS"] = "4: br-osac-fabric    inet 192.168.162.2/24 scope global br-osac-fabric\n"
    result = run_bash(tmp_path, script, environment)
    assert result.returncode == 0, result.stderr

    environment["LEAF_EXISTS"] = "0"
    result = run_bash(tmp_path, script, environment)
    assert result.returncode == 0, result.stderr


def test_bmaas_storage_pool_reuses_an_active_pool(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    calls = tmp_path / "calls"
    disk_dir = tmp_path / "disks"
    virsh_script = bin_dir / "virsh"
    virsh_script.write_text(
        "#!/bin/sh\n"
        'printf "virsh %s\\n" "$*" >>"$CALLS"\n'
        'case "$*" in\n'
        '  "pool-info bmh-test") printf "Name: bmh-test\\nState: running\\n" ;;\n'
        '  "pool-dumpxml bmh-test") printf "<pool><target><path>%s</path></target></pool>\\n" "$DISK_DIR" ;;\n'
        '  pool-start*) exit 99 ;;\n'
        "  *) exit 1 ;;\n"
        "esac\n"
    )
    virsh_script.chmod(0o755)
    helper = function_block("bmaas_vm_storage_pool_name", "bmaas_create_virtual_bmh")
    script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
MGMT_CLONE_NAME=test
BMAAS_VM_DISK_DIR={shlex.quote(str(disk_dir))}
{helper}
bmaas_ensure_vm_storage_pool
"""
    result = run_bash(
        tmp_path,
        script,
        {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "CALLS": str(calls),
            "DISK_DIR": str(disk_dir),
        },
    )
    assert result.returncode == 0, result.stderr
    lines = calls.read_text().splitlines()
    assert any(line == "virsh pool-info bmh-test" for line in lines)
    assert not any(line.startswith("virsh pool-start") for line in lines)
    assert disk_dir.is_dir()


def test_bmaas_normalize_host_nic_moves_boot_nic_and_removes_only_legacy_lab_nic(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    calls = tmp_path / "calls"
    normalized = tmp_path / "normalized"
    virsh_script = bin_dir / "virsh"
    virsh_script.write_text(
        "#!/bin/sh\n"
        'printf "virsh %s\\n" "$*" >>"$CALLS"\n'
        'case "$*" in\n'
        '  "domiflist virtual-bmh-test")\n'
        '    printf "%s\\n" " Interface   Type     Source           Model    MAC"\n'
        '    printf "%s\\n" "--------------------------------------------------------------------"\n'
        '    if [ -f "$NORMALIZED" ]; then\n'
        '      printf " vnet1       bridge   br-bmaas-l1      virtio   52:54:00:bb:cc:ab\\n"\n'
        '    else\n'
        '      printf " vnet528     bridge   br-bmaas-l1      virtio   52:54:00:ba:aa:01\\n"\n'
        '      printf " vnet529     bridge   br-osac-fabric   virtio   52:54:00:bb:cc:ab\\n"\n'
        '    fi ;;\n'
        '  "domstate virtual-bmh-test") printf "shut off\\n" ;;\n'
        '  detach-interface*) : >"$NORMALIZED" ;;\n'
        '  attach-interface*) : >"$NORMALIZED" ;;\n'
        '  *) exit 0 ;;\n'
        "esac\n"
    )
    virsh_script.chmod(0o755)
    oc_script = bin_dir / "oc"
    oc_script.write_text(
        "#!/bin/sh\n"
        'case "$*" in\n'
        "  *jsonpath*) printf '52:54:00:bb:cc:ab' ;;\n"
        '  *"-o json"*) printf \'{"metadata":{},"spec":{"bootMACAddress":"52:54:00:bb:cc:ab"}}\' ;;\n'
        "  *) exit 1 ;;\n"
        "esac\n"
    )
    oc_script.chmod(0o755)
    helper = function_block("bmaas_normalize_host_nic", "bmaas_prepare_hosts")
    script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ :; }}
BMAAS_LEGACY_FABRIC_MAC=52:54:00:ba:aa:01
{helper}
bmaas_normalize_host_nic virtual-bmh-test host-inventory br-bmaas-l1
"""
    result = run_bash(
        tmp_path,
        script,
        {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "CALLS": str(calls),
            "NORMALIZED": str(normalized),
        },
    )
    assert result.returncode == 0, result.stderr
    call_lines = calls.read_text().splitlines()
    assert any(
        line.startswith("virsh detach-interface virtual-bmh-test bridge --mac 52:54:00:ba:aa:01")
        for line in call_lines
    )
    assert any(
        line.startswith("virsh detach-interface virtual-bmh-test bridge --mac 52:54:00:bb:cc:ab")
        for line in call_lines
    )
    assert any(
        line.startswith(
            "virsh attach-interface --domain virtual-bmh-test --type bridge --source br-bmaas-l1"
        )
        and "52:54:00:bb:cc:ab" in line
        for line in call_lines
    )


def test_bmaas_provisioning_path_requires_access_port_and_fabric_services(tmp_path):
    helper = function_block("bmaas_provisioning_vlan_id", "bmaas_register_prepared_host")
    inventory = tmp_path / "inventory.yml"
    inventory.write_text(
        "all:\n"
        "  vars:\n"
        "    agentless_net_provisioning_network:\n"
        "      name: agentless-provisioning\n"
        "      vlan_id: 1\n"
    )
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    docker_script = bin_dir / "docker"
    docker_script.write_text(
        "#!/bin/sh\n"
        'case "$*" in\n'
        '  *"kill -0"*) exit "${FAKE_DHCP_ALIVE:-0}" ;;\n'
        '  *"nslookup"*) exit "${FAKE_NSLOOKUP:-0}" ;;\n'
        '  *"ip route show default dev eth2"*) exit "${FAKE_EGRESS_ROUTE:-0}" ;;\n'
        "  *) exit 0 ;;\n"
        "esac\n"
    )
    docker_script.chmod(0o755)
    oc_script = bin_dir / "oc"
    oc_script.write_text("#!/bin/sh\nprintf '10.0.0.1\\n'\n")
    oc_script.chmod(0o755)
    script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ :; }}
CONTAINERLAB_INVENTORY={shlex.quote(str(inventory))}
CONTAINERLAB_NET_NODE=net-node
FABRIC_DNS_PID_FILE=/run/dnsmasq.pid
FABRIC_DNS_SERVER=192.168.184.2
switch_admin_exec() {{
    printf '%s\\n' "${{FAKE_VLAN_JSON}}"
}}
{helper}
bmaas_assert_provisioning_path leaf-1 swp5
"""
    good = {
        "PATH": f"{bin_dir}:{os.environ['PATH']}",
        "FAKE_VLAN_JSON": json.dumps(
            [
                {
                    "ifname": "swp5",
                    "vlans": [
                        {"vlan": 1, "flags": ["PVID", "Egress Untagged"]}
                    ],
                }
            ]
        ),
    }
    result = run_bash(tmp_path, script, good)
    assert result.returncode == 0, result.stderr

    bad_vlan = dict(good)
    bad_vlan["FAKE_VLAN_JSON"] = json.dumps(
        [
            {
                "ifname": "swp5",
                "vlans": [{"vlan": 10, "flags": ["PVID", "Egress Untagged"]}],
            }
        ]
    )
    result = run_bash(tmp_path, script, bad_vlan)
    assert result.returncode != 0
    assert "not an access port on the provisioning VLAN 1" in result.stderr

    no_route = dict(good)
    no_route["FAKE_EGRESS_ROUTE"] = "1"
    result = run_bash(tmp_path, script, no_route)
    assert result.returncode != 0
    assert "no default egress route" in result.stderr


def test_fabric_default_vlan_dns_keeps_hub_routes_on_the_fabric_endpoint() -> None:
    block = function_block("ensure_fabric_provisioning_dns", "ensure_fabric_isolation")
    assert "listen-address=${address}" in block
    assert "interface=eth1" in block
    assert "local=/${base_domain}/" in block
    assert "address=/.${cluster_domain}/${hub_address}" in block
    assert "nslookup -type=A" in block
    assert "dhcp-range=${dhcp_range},255.255.255.0,12h" in block
    assert "dhcp-option=option:router,${address}" in block
    assert "dhcp-option=option:dns-server,${address}" in block
    assert "192.168.184.240" not in block

def test_resolve_mgmt_network_separates_admin_and_hub_primary(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    virsh = bin_dir / "virsh"
    virsh.write_text(
        "#!/bin/sh\n"
        'case "$*" in\n'
        '  "net-info test-infra-admin-agentless-lab-mgmt") printf "Name: test-infra-admin-agentless-lab-mgmt\\nActive: yes\\nBridge: br-osac-admin\\n" ;;\n'
        '  "net-dumpxml test-infra-admin-agentless-lab-mgmt") printf "%s\\n" "<network><bridge name=\'br-osac-admin\'/><ip family=\'ipv4\' address=\'192.168.188.1\' prefix=\'24\'/></network>" ;;\n'
        '  "net-info test-infra-net-agentless-lab-mgmt") printf "Name: test-infra-net-agentless-lab-mgmt\\nActive: yes\\nBridge: br-agentles\\n" ;;\n'
        '  "net-dumpxml test-infra-net-agentless-lab-mgmt") printf "%s\\n" "<network><bridge name=\'br-agentles\'/><ip family=\'ipv4\' address=\'192.168.162.1\' prefix=\'24\'><dhcp><range start=\'192.168.162.128\' end=\'192.168.162.254\'/></dhcp></ip></network>" ;;\n'
        "  *) exit 1 ;;\n"
        "esac\n"
    )
    virsh.chmod(0o755)
    helper = function_block("ensure_admin_network_defined", "resolve_fabric_network")
    script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
MGMT_LIBVIRT_NET=test-infra-net-agentless-lab-mgmt
ADMIN_LIBVIRT_NET=test-infra-admin-agentless-lab-mgmt
ADMIN_BRIDGE=br-osac-admin
ADMIN_GATEWAY=192.168.188.1
ADMIN_SUBNET=192.168.188.0/24
ADMIN_PREFIX=192.168.188
{helper}
resolve_mgmt_network
printf 'MGMT=%s|%s|%s|%s|%s\\n' "$MGMT_BRIDGE" "$MGMT_CIDR" "$MGMT_GW" "$MGMT_PREFIX" "$MGMT_DHCP_RANGES"
printf 'HUB=%s|%s|%s|%s|%s\\n' "$HUB_PRIMARY_BRIDGE" "$HUB_PRIMARY_CIDR" "$HUB_PRIMARY_GW" "$HUB_PRIMARY_PREFIX" "$HUB_PRIMARY_DHCP_RANGES"
"""
    result = run_bash(tmp_path, script, {"PATH": f"{bin_dir}:{os.environ['PATH']}"})
    assert result.returncode == 0, result.stderr
    assert "MGMT=br-osac-admin|192.168.188.0/24|192.168.188.1|192.168.188|" in result.stdout
    assert "HUB=br-agentles|192.168.162.0/24|192.168.162.1|192.168.162|192.168.162.128-192.168.162.254" in result.stdout


def test_admin_host_isolation_allows_only_ssh_to_admin_endpoints(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    calls = tmp_path / "calls"
    calls.write_text("")
    for name in ("iptables", "docker"):
        path = bin_dir / name
        if name == "iptables":
            body = (
                "#!/bin/sh\n"
                'printf \'iptables %s\\n\' "$*" >>"$CALLS"\n'
                'case "$*" in\n'
                '  "-C "*|*" -C "*) exit 1 ;;\n'
                "  *) exit 0 ;;\n"
                "esac\n"
            )
        else:
            body = (
                "#!/bin/sh\n"
                'printf \'docker %s\\n\' "$*" >>"$CALLS"\n'
                'case "$1 $2" in\n'
                '  "inspect -f") printf "agentless-lab-mgmt\\n" ;;\n'
                '  "inspect "*) exit 0 ;;\n'
                "  *) exit 0 ;;\n"
                "esac\n"
            )
        path.write_text(body)
        path.chmod(0o755)
    sudo = bin_dir / "sudo"
    sudo.write_text('#!/bin/sh\nexec "$@"\n')
    sudo.chmod(0o755)
    helper = function_block("ensure_admin_host_isolation", "hub_node_exec")
    script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ :; }}
MGMT_BRIDGE=br-osac-admin
MGMT_CIDR=192.168.188.0/24
HUB_PRIMARY_BRIDGE=br-agentles
HUB_PRIMARY_CIDR=192.168.162.0/24
ADMIN_NETWORK=agentless-lab-admin
ADMIN_SWITCH_ONE_ADDRESS=192.168.188.11
ADMIN_SWITCH_TWO_ADDRESS=192.168.188.12
ADMIN_NETNODE_ADDRESS=192.168.188.30
ADMIN_HUB_ADDRESS=192.168.188.10
ADMIN_GATEWAY=192.168.188.1
ADMIN_NETNODE_SSH_PORT=2222
CONTAINERLAB_UPSTREAM_ROUTER=clab-agentless-net-lab-upstream-router
{helper}
ensure_admin_host_isolation
"""
    result = run_bash(
        tmp_path,
        script,
        {"PATH": f"{bin_dir}:{os.environ['PATH']}", "CALLS": str(calls)},
    )
    assert result.returncode == 0, result.stderr
    lines = calls.read_text().splitlines()
    assert "docker network disconnect -f agentless-lab-mgmt clab-agentless-net-lab-upstream-router" in lines
    assert "iptables -A OSAC-ADMIN-FWD -s 192.168.188.10/32 -d 192.168.188.11/32 -p tcp --dport 22 -j ACCEPT" in lines
    assert "iptables -A OSAC-ADMIN-FWD -s 192.168.188.10/32 -d 192.168.188.12/32 -p tcp --dport 22 -j ACCEPT" in lines
    assert "iptables -A OSAC-ADMIN-FWD -s 192.168.188.10/32 -d 192.168.188.30/32 -p tcp --dport 2222 -j ACCEPT" in lines
    assert "iptables -A OSAC-ADMIN-FWD -j DROP" in lines
    assert "iptables -I FORWARD 1 -i br-osac-admin -o br-osac-admin -j OSAC-ADMIN-FWD" in lines
    assert "iptables -I INPUT 1 -i br-osac-admin -j OSAC-ADMIN-IN" in lines
    assert "iptables -I OUTPUT 1 -o br-osac-admin -j OSAC-ADMIN-OUT" in lines
    assert "iptables -t nat -D POSTROUTING -s 192.168.188.0/24 ! -o br-osac-admin -j MASQUERADE" in lines
    assert "iptables -t nat -D POSTROUTING -s 192.168.162.0/24 ! -o br-agentles -j MASQUERADE" in lines


def test_hub_fabric_attachment_uses_fabric_default_and_scoped_isolation(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    calls = tmp_path / "calls"
    calls.write_text("")
    scripts = {
        "virsh": (
            "#!/bin/sh\n"
            'case "$*" in\n'
            '  "domiflist hub-vm") printf " -           bridge   br-osac-fabric   virtio   52:54:00:fa:00:10\\n" ;;\n'
            "  *) exit 0 ;;\n"
            "esac\n"
        ),
        "ip": (
            "#!/bin/sh\n"
            'printf \'ip %s\\n\' "$*" >>"$CALLS"\n'
            'case "$*" in\n'
            '  "-o link show") printf "10: enp6s0: <BROADCAST,MULTICAST,UP> mtu 1500 link/ether 52:54:00:fa:00:10 brd ff:ff:ff:ff:ff:ff\\n" ;;\n'
            '  "-o -4 addr show dev enp6s0") printf "10: enp6s0    inet 192.168.184.10/24 scope global enp6s0\\n" ;;\n'
            '  "route show default") : ;;\n'
            '  "route show default dev "*) : ;;\n'
            '  "route get "*) printf "%s via 192.168.184.2 dev enp6s0 src 192.168.184.10\\n" "$3" ;;\n'
            "  *) exit 0 ;;\n"
            "esac\n"
        ),
        "nmcli": (
            "#!/bin/sh\n"
            'printf \'nmcli %s\\n\' "$*" >>"$CALLS"\n'
            'case "$*" in\n'
            '  "-t -f NAME connection show") printf "other\\n" ;;\n'
            '  "-t -f DEVICE,NAME connection show --active") : ;;\n'
            "  *) exit 0 ;;\n"
            "esac\n"
        ),
        "iptables": (
            "#!/bin/sh\n"
            'printf \'iptables %s\\n\' "$*" >>"$CALLS"\n'
            'case "$*" in\n'
            '  "-C "*|*" -C "*) exit 1 ;;\n'
            "  *) exit 0 ;;\n"
            "esac\n"
        ),
        "sysctl": (
            "#!/bin/sh\n"
            'printf \'sysctl %s\\n\' "$*" >>"$CALLS"\n'
            'case "$*" in\n'
            '  "-n net.ipv4.ip_forward") printf "1\\n" ;;\n'
            "  *) exit 0 ;;\n"
            "esac\n"
        ),
    }
    for name, body in scripts.items():
        path = bin_dir / name
        path.write_text(body)
        path.chmod(0o755)
    helper = function_block("ensure_hub_fabric_attachment", "ensure_lab_metallb_fabric_endpoint")
    script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ :; }}
hub_node_exec() {{ "$@"; }}
MGMT_VM_NAME=hub-vm
FABRIC_HUB_MAC=52:54:00:fa:00:10
FABRIC_BRIDGE=br-osac-fabric
FABRIC_HUB_ADDRESS=192.168.184.10
FABRIC_NETNODE_ADDRESS=192.168.184.2
FABRIC_EXTERNAL_SUBNETS=(10.200.0.0/16 198.18.0.0/24 192.0.2.0/24)
HUB_PRIMARY_CIDR=192.168.162.0/24
MGMT_CIDR=192.168.188.0/24
{helper}
ensure_hub_fabric_attachment
printf 'INTERFACE=%s\\n' "$FABRIC_HUB_INTERFACE"
"""
    result = run_bash(
        tmp_path,
        script,
        {"PATH": f"{bin_dir}:{os.environ['PATH']}", "CALLS": str(calls)},
    )
    assert result.returncode == 0, result.stderr
    assert "INTERFACE=enp6s0" in result.stdout
    lines = calls.read_text().splitlines()
    assert any(
        "nmcli connection add type ethernet ifname enp6s0" in line
        and "ipv4.never-default yes" in line
        and "ipv4.gateway" not in line
        for line in lines
    )
    assert not any("ipv4.gateway 192.168.184.2" in line for line in lines)


def test_fabric_isolation_orders_admin_gateway_before_hub_primary_move() -> None:
    block = function_block("ensure_fabric_isolation", "ensure_hub_fabric_dns")
    calls = [
        "ensure_netnode_isolation",
        "ensure_netnode_hub_gateway",
        "ensure_admin_hub_attachment",
        "ensure_hub_host_api_entry",
        "ensure_hub_primary_on_fabric",
        "ensure_hub_fabric_attachment",
        "ensure_hub_provisioning_heartbeat_path",
    ]
    positions = [block.index(call) for call in calls]
    assert positions == sorted(positions)

    gateway = function_block("ensure_netnode_hub_gateway", "ensure_aap_ssh_key")
    assert gateway.index("while iptables -C FORWARD -j OSAC-ADMIN-ROUTE") \
        < gateway.index("iptables -I FORWARD 1 -j OSAC-ADMIN-ROUTE")
    assert gateway.index("while iptables -C INPUT -i eth1") \
        < gateway.index("iptables -I INPUT 1 -i eth1")
    assert 'iptables -t nat -C POSTROUTING -s "$fabric_cidr" -o eth2 -j MASQUERADE' in gateway
    assert 'iptables -t nat -I POSTROUTING 1 -s "$fabric_cidr" -o eth2 -j MASQUERADE' in gateway
    assert '"$ADMIN_NETNODE_SSH_PORT" "$FABRIC_SUBNET"' in gateway


def test_hub_primary_static_config_precedes_tap_move_and_persists_domain(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    calls = tmp_path / "calls"
    calls.write_text("")
    fixture = tmp_path / "domain.xml"
    fixture.write_text(
        "<domain type='kvm'><devices>"
        "<interface type='network'><mac address='02:00:00:cd:d0:9c'/>"
        "<source network='test-infra-net-agentless-lab-mgmt'/>"
        "<model type='virtio'/></interface>"
        "<interface type='bridge'><mac address='52:54:00:fa:00:10'/>"
        "<source bridge='br-osac-fabric'/><model type='virtio'/></interface>"
        "</devices></domain>"
    )
    defined = tmp_path / "defined.xml"

    scripts = {
        "virsh": (
            "#!/bin/sh\n"
            'case "$*" in\n'
            '  "net-info test-infra-net-agentless-lab-mgmt") printf "Bridge: br-agentles\\n" ;;\n'
            '  "domiflist hub-vm") printf " vnet304 network test-infra-net-agentless-lab-mgmt virtio 02:00:00:cd:d0:9c\\n"; '
            'awk \'BEGIN { for (i = 0; i < 20000; i++) print " filler" }\' ;;\n'
            '  "dumpxml --inactive hub-vm") cat "$DOMAIN_XML" ;;\n'
            '  define\\ *) cp "$2" "$DEFINED_XML" ;;\n'
            '  net-destroy*) printf \'virsh %s\\n\' "$*" >>"$CALLS" ;;\n'
            "  *) exit 0 ;;\n"
            "esac\n"
        ),
        "ip": (
            "#!/bin/sh\n"
            'printf \'ip %s\\n\' "$*" >>"$CALLS"\n'
            'case "$*" in\n'
            '  "-o link show dev vnet304") '
            'printf "5226: vnet304: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500 '
            'link/ether fe:00:00:cd:d0:9c brd ff:ff:ff:ff:ff:ff master br-agentles state UNKNOWN\\n" ;;\n'
            "  *) exit 0 ;;\n"
            "esac\n"
        ),
        "ping": "#!/bin/sh\nprintf 'ping %s\\n' \"$*\" >>\"$CALLS\"\n",
        "sudo": "#!/bin/sh\nprintf 'sudo %s\\n' \"$*\" >>\"$CALLS\"\nexec \"$@\"\n",
    }
    for name, body in scripts.items():
        path = bin_dir / name
        path.write_text(body)
        path.chmod(0o755)

    helper = function_block("ensure_hub_primary_on_fabric", "ensure_netnode_hub_gateway")
    script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ :; }}
hub_node_exec() {{ printf 'hub_node_exec\\n' >>"$CALLS"; }}
MGMT_VM_NAME=hub-vm
MGMT_LIBVIRT_NET=test-infra-net-agentless-lab-mgmt
SECONDARY_LIBVIRT_NET=test-infra-secondary-network-agentless-lab-mgmt
FABRIC_BRIDGE=br-osac-fabric
HUB_PRIMARY_ADDRESS=192.168.162.10
HUB_PRIMARY_GW=192.168.162.1
HUB_FABRIC_GATEWAY=192.168.162.1
{helper}
ensure_hub_primary_on_fabric
"""
    result = run_bash(
        tmp_path,
        script,
        {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "CALLS": str(calls),
            "DOMAIN_XML": str(fixture),
            "DEFINED_XML": str(defined),
        },
    )
    assert result.returncode == 0, result.stderr
    lines = calls.read_text().splitlines()
    first_hub = lines.index("hub_node_exec")
    move = next(i for i, line in enumerate(lines)
                if line == "ip link set dev vnet304 master br-osac-fabric")
    destroy = next(i for i, line in enumerate(lines)
                  if line == "virsh net-destroy test-infra-net-agentless-lab-mgmt")
    assert first_hub < move < destroy
    assert max(i for i, line in enumerate(lines) if line == "hub_node_exec") > destroy
    assert any(line.startswith("ping -c1 -W1 192.168.162.10") for line in lines)

    import xml.etree.ElementTree as ET

    root = ET.parse(defined).getroot()
    interfaces = root.findall(".//interface")
    primary = next(i for i in interfaces
                   if i.find("mac").attrib["address"] == "02:00:00:cd:d0:9c")
    assert primary.attrib["type"] == "bridge"
    source = primary.find("source")
    assert source.attrib == {"bridge": "br-osac-fabric"}
    secondary = next(i for i in interfaces
                     if i.find("mac").attrib["address"] == "52:54:00:fa:00:10")
    assert secondary.find("source").attrib == {"bridge": "br-osac-fabric"}


def test_hub_provisioning_heartbeat_path_enables_loose_rp_filter(tmp_path):
    helper = function_block(
        "ensure_hub_provisioning_heartbeat_path",
        "ensure_fabric_isolation",
    )
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    calls = tmp_path / "calls"
    state = tmp_path / "rp_filter"
    state.write_text("1\n")
    ip = bin_dir / "ip"
    ip.write_text(
        "#!/bin/sh\n"
        'printf "ip %s\\n" "$*" >>"$CALLS"\n'
        'if [ "${MISSING:-0}" = 1 ]; then exit 1; fi\n'
        'case "$*" in "link show dev br-ex") exit 0 ;; *) exit 1 ;; esac\n'
    )
    ip.chmod(0o755)
    sysctl = bin_dir / "sysctl"
    sysctl.write_text(
        "#!/bin/sh\n"
        'printf "sysctl %s\\n" "$*" >>"$CALLS"\n'
        'case "$1 $2" in\n'
        '  "-n net.ipv4.conf.br-ex.rp_filter") cat "$STATE" ;;\n'
        '  "-w net.ipv4.conf.br-ex.rp_filter=2") printf "2\\n" >"$STATE" ;;\n'
        "  *) exit 1 ;;\n"
        "esac\n"
    )
    sysctl.chmod(0o755)
    script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ printf '%s\\n' "$*"; }}
hub_node_exec() {{ "$@"; }}
{helper}
ensure_hub_provisioning_heartbeat_path
ensure_hub_provisioning_heartbeat_path
"""
    result = run_bash(
        tmp_path,
        script,
        {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "CALLS": str(calls),
            "STATE": str(state),
        },
    )
    assert result.returncode == 0, result.stderr
    assert state.read_text().strip() == "2"
    assert result.stdout.splitlines() == [
        "Enabled loose reverse-path filtering on hub br-ex for provisioning heartbeats.",
        "Reusing hub br-ex with loose reverse-path filtering for provisioning heartbeats.",
    ]
    assert calls.read_text().splitlines().count(
        "sysctl -w net.ipv4.conf.br-ex.rp_filter=2"
    ) == 1


def test_netnode_package_retry_temporarily_routes_through_docker_bridge() -> None:
    block = function_block("prepare_containerlab_net_node", "prepare_containerlab_frr")
    route = block.index("ip route replace default via 172.17.0.1 dev net-download")
    retry = block.index("apk add --no-cache", block.index("retrying through the Docker bridge"))
    restore = block.index("sh -c 'ip route replace $1'", retry)
    disconnect = block.index("restore_netnode_download_network", restore)
    assert block.index("docker network connect") < route < retry < restore < disconnect


def test_outer_edge_nat_only_matches_traffic_from_the_lab_edge_bridge() -> None:
    block = function_block("ensure_upstream_router_edge_and_isolation", "ensure_fabric_provisioning_dns")
    assert '-D POSTROUTING -s "$route_spec" ! -o "$LAB_EDGE_BRIDGE" -j MASQUERADE' in block
    assert '-A PREROUTING -i "$LAB_EDGE_BRIDGE" -j MARK' in block
    assert 'POSTROUTING -s "$route_spec" -m mark --mark "$LAB_EDGE_NAT_MARK" ! -o "$LAB_EDGE_BRIDGE" -j MASQUERADE' in block


def test_netnode_hub_gateway_snats_fabric_egress_before_outer_edge(tmp_path: Path) -> None:
    helper = function_block("ensure_netnode_hub_gateway", "ensure_aap_ssh_key")
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    docker_log = tmp_path / "docker.args"
    fake_docker = bin_dir / "docker"
    fake_docker.write_text(
        """#!/bin/sh
printf '%s\\n' "$*" >"$FAKE_DOCKER_LOG"
"""
    )
    fake_docker.chmod(0o755)
    script = f"""
set -euo pipefail
CONTAINERLAB_NET_NODE=clab-test-net-node
HUB_FABRIC_GATEWAY=192.168.162.1
HUB_PRIMARY_CIDR=192.168.162.0/24
HUB_PRIMARY_ADDRESS=192.168.162.10
MGMT_CIDR=192.168.188.0/24
ADMIN_NETNODE_ADDRESS=192.168.188.30
ADMIN_SWITCH_ONE_ADDRESS=192.168.188.11
ADMIN_SWITCH_TWO_ADDRESS=192.168.188.12
ADMIN_NETNODE_SSH_PORT=2222
FABRIC_SUBNET=192.168.184.0/24
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
{helper}
ensure_netnode_hub_gateway
"""

    result = run_bash(
        tmp_path,
        script,
        env={
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "FAKE_DOCKER_LOG": str(docker_log),
        },
    )

    assert result.returncode == 0, result.stderr
    call = docker_log.read_text()
    assert 'iptables -t nat -C POSTROUTING -s "$fabric_cidr" -o eth2 -j MASQUERADE' in call
    assert 'iptables -t nat -I POSTROUTING 1 -s "$fabric_cidr" -o eth2 -j MASQUERADE' in call
    assert call.rstrip().endswith(
        "192.168.188.12 2222 192.168.184.0/24"
    )


def test_tenant_exists_is_false_when_private_get_fails_under_conditional(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    oc = bin_dir / "oc"
    oc.write_text(
        "#!/bin/sh\n"
        'case "$1" in\n'
        "  port-forward)\n"
        "    port=''\n"
        "    for arg in \"$@\"; do\n"
        "      case \"$arg\" in *:8001) port=\"${arg%%:*}\" ;; esac\n"
        "    done\n"
        '    printf "Forwarding from 127.0.0.1:%s\\n" "$port"\n'
        "    exec sleep 30\n"
        "    ;;\n"
        '  create) printf "fake-token\\n" ;;\n'
        "  *) exit 1 ;;\n"
        "esac\n"
    )
    oc.chmod(0o755)
    grpcurl = bin_dir / "grpcurl"
    grpcurl.write_text("#!/bin/sh\nexit 69\n")
    grpcurl.chmod(0o755)
    helper = (
        function_block("private_api_call", "quota_default_name")
        + "\n"
        + function_block("tenant_exists", "private_api_call")
    )
    script = f"""
set -euo pipefail
TEMP_DIR={shlex.quote(str(tmp_path))}
OSAC_NAMESPACE=agentless-lab
OSAC_TENANT=agentless-lab
{helper}
if tenant_exists; then exit 42; fi
exit 0
"""
    result = run_bash(tmp_path, script, {"PATH": f"{bin_dir}:{os.environ['PATH']}"})
    assert result.returncode == 0, result.stderr


def test_osac_domains_derive_base_domain_from_dns_config(tmp_path):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    oc = bin_dir / "oc"
    oc.write_text(
        "#!/bin/sh\n"
        'case "$*" in\n'
        "  'get ingresses.config/cluster -o jsonpath={.spec.domain}') "
        "printf 'apps.example.test' ;;\n"
        "  'get dns.config/cluster -o jsonpath={.spec.baseDomain}') "
        "printf 'example.test' ;;\n"
        "  *) exit 1 ;;\n"
        "esac\n"
    )
    oc.chmod(0o755)
    helper = function_block("resolve_osac_domains", "ensure_fabric_provisioning_dns")
    script = f"""
set -euo pipefail
{helper}
resolve_osac_domains
"""
    result = run_bash(tmp_path, script, {"PATH": f"{bin_dir}:{os.environ['PATH']}"})
    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == ["apps.example.test", "example.test"]
    host_entry = function_block("ensure_hub_host_api_entry", "ensure_hub_primary_on_fabric")
    assert 'api_host="api.${base_domain}"' in host_entry
    assert 'api_int_host="api-int.${base_domain}"' in host_entry
    primary = function_block("ensure_hub_primary_on_fabric", "ensure_netnode_hub_gateway")
    assert 'dns=${address};' in primary
    assert 'ignore-auto-dns=true' in primary
    hub_dns = function_block("ensure_hub_fabric_dns", "ensure_hub_host_api_entry")
    assert "local=/${base_domain}/" in hub_dns
    assert "oc delete pods -n openshift-dns" in hub_dns


def test_caas_assisted_service_preflight_blocks_cluster_creation_for_caas_only() -> None:
    up = function_block("vlan_infra_up", "vlan_infra_prepare_cleanup")
    assert "caas_assisted_service_access_preflight" in up
    assert up.index("wait_for_tenant_default_networking") < up.index(
        "caas_assisted_service_access_preflight"
    )
    assert up.index("assert_fabric_isolation") < up.index(
        "caas_assisted_service_access_preflight"
    )
    assert '[[ "${VLAN_E2E_SUITE:-}" == caas' in up
    assert 'caas_assisted_service_access_preflight \\\n        || die' in up
    runner = CAAS_RUNNER.read_text()
    assert runner.index("vlan_infra_up") < runner.index("if ! run_caas_suite; then")
    assert 'caas_preflight_cleanup_probe "$CAAS_PREFLIGHT_PROBE_STATE_FILE"' in INFRA_SOURCE


def test_caas_runner_reasserts_tenant_dhcp_dns_during_waits() -> None:
    source = (REPO_ROOT / "vlan-e2e-caas.sh").read_text()
    for function in (
        "caas_wait_for_cluster",
        "caas_wait_for_conditions",
        "caas_wait_for_worker_ip",
    ):
        start = source.index(f"\n{function}() {{") + 1
        end = source.index("\n}\n", start)
        block = source[start:end]
        assert "caas_maintain_tenant_management_path" in block
    maintain = source[source.index("\ncaas_maintain_tenant_management_path() {"):]
    maintain = maintain[: maintain.index("\n}\n")]
    assert "caas_ensure_tenant_dhcp_dns" in maintain
    assert "caas_ensure_hub_api_hairpin" in maintain
    assert "caas_ensure_hub_ingress_hairpin" in maintain
    assert "caas_ensure_tenant_ingress_hairpin" in maintain
    assert "caas_publish_management_route_hosts" in maintain
    ensure = source[source.index("\ncaas_ensure_tenant_dhcp_dns() {"):]
    ensure = ensure[: ensure.index("\n}\n")]
    assert 'caas_preflight_ensure_tenant_dhcp_dns "$CAAS_SUBNET_ID" "$FABRIC_DNS_SERVER"' in ensure
    assert "for ((attempt = 1; attempt <= 5; attempt++))" in ensure


def test_caas_assisted_service_preflight_blocks_and_cleans_after_probe_failure(tmp_path):
    helper = function_block("caas_assisted_service_access_preflight", "assert_fabric_isolation")
    events = tmp_path / "events"
    script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ printf '%s\\n' "$*"; }}
{helper}
TEMP_DIR={shlex.quote(str(tmp_path))}
CAAS_ASSISTED_EDGE_LISTEN_ADDRESS=192.0.2.2
FABRIC_HUB_ADDRESS=192.168.184.10
FABRIC_DNS_SERVER=192.168.184.2
CAAS_PREFLIGHT_PROBE_STATE_FILE=""
caas_preflight_default_subnet_id() {{ printf 'subnet-1\\n'; }}
caas_preflight_cleanup_tenant_api_bridge() {{ return 0; }}
caas_preflight_virtual_network_id() {{ printf 'vn-1\\n'; }}
caas_preflight_assisted_service_host() {{ printf 'assisted.example.test\\n'; }}
caas_preflight_nat_gateway_external_ip() {{ printf '198.18.0.1\\n'; }}
caas_preflight_tenant_host_interface() {{ printf 'osacvn1234h\\n'; }}
caas_preflight_prepare_ingress_ca() {{ : > "$1"; }}
caas_preflight_write_edge_state() {{ return 0; }}
caas_preflight_assert_backend() {{ return 0; }}
caas_preflight_ensure_edge_proxy() {{ return 0; }}
caas_preflight_ensure_tenant_dns() {{ return 0; }}
caas_preflight_ensure_hub_ipv4_forwarding() {{
    printf 'hub-forwarding\\n' >> {shlex.quote(str(events))}
    return 0
}}
caas_preflight_ensure_tenant_dhcp_dns() {{ return 0; }}
caas_preflight_run_probe() {{
    printf '{{}}' >"$1"
    printf 'probe\\n' >> {shlex.quote(str(events))}
    return 1
}}
caas_preflight_cleanup_probe() {{
    printf 'cleanup\\n' >> {shlex.quote(str(events))}
    rm -f "$1"
    return 0
}}
if caas_assisted_service_access_preflight; then
    exit 20
fi
dual_state=$CAAS_PREFLIGHT_PROBE_STATE_FILE
test ! -e "$dual_state"
"""
    result = run_bash(tmp_path, script)
    assert result.returncode == 0, result.stderr
    assert events.read_text().splitlines() == [
        "hub-forwarding",
        "probe",
        "cleanup",
    ]
    assert not (tmp_path / "caas-preflight-probe.json").exists()


def test_caas_assisted_service_preflight_cleans_after_success_and_cleanup_failure(tmp_path):
    helper = function_block("caas_assisted_service_access_preflight", "assert_fabric_isolation")
    events = tmp_path / "events"
    script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ :; }}
{helper}
TEMP_DIR={shlex.quote(str(tmp_path))}
CAAS_ASSISTED_EDGE_LISTEN_ADDRESS=192.0.2.2
FABRIC_HUB_ADDRESS=192.168.184.10
FABRIC_DNS_SERVER=192.168.184.2
CAAS_PREFLIGHT_PROBE_STATE_FILE=""
caas_preflight_default_subnet_id() {{ printf 'subnet-1\\n'; }}
caas_preflight_cleanup_tenant_api_bridge() {{ return 0; }}
caas_preflight_virtual_network_id() {{ printf 'vn-1\\n'; }}
caas_preflight_assisted_service_host() {{ printf 'assisted.example.test\\n'; }}
caas_preflight_nat_gateway_external_ip() {{ printf '198.18.0.1\\n'; }}
caas_preflight_tenant_host_interface() {{ printf 'osacvn1234h\\n'; }}
caas_preflight_prepare_ingress_ca() {{ : > "$1"; }}
caas_preflight_write_edge_state() {{ return 0; }}
caas_preflight_assert_backend() {{ return 0; }}
caas_preflight_ensure_edge_proxy() {{ return 0; }}
caas_preflight_ensure_tenant_dns() {{ return 0; }}
caas_preflight_ensure_hub_ipv4_forwarding() {{
    printf 'hub-forwarding\\n' >> {shlex.quote(str(events))}
    return "${{HUB_FORWARDING_RC:-0}}"
}}
caas_preflight_ensure_tenant_dhcp_dns() {{
    printf 'dhcp-dns\\n' >> {shlex.quote(str(events))}
    return "${{DHCP_RC:-0}}"
}}
caas_preflight_run_probe() {{ printf '{{}}' >"$1"; printf 'probe\\n' >> {shlex.quote(str(events))}; }}
caas_preflight_cleanup_probe() {{
    printf 'cleanup\\n' >> {shlex.quote(str(events))}
    if [[ "${{CLEANUP_RC:-0}}" == 0 ]]; then
        rm -f "$1"
    fi
    return "${{CLEANUP_RC:-0}}"
}}
caas_assisted_service_access_preflight
"""
    result = run_bash(tmp_path, script)
    assert result.returncode == 0, result.stderr
    assert events.read_text().splitlines() == [
        "hub-forwarding",
        "probe",
        "cleanup",
        "dhcp-dns",
    ]
    assert not (tmp_path / "caas-preflight-probe.json").exists()

    events.unlink()
    failed = run_bash(
        tmp_path,
        script.replace("caas_assisted_service_access_preflight\n", "if caas_assisted_service_access_preflight; then exit 20; fi\n"),
        {"CLEANUP_RC": "1"},
    )
    assert failed.returncode == 0, failed.stderr
    assert events.read_text().splitlines() == ["hub-forwarding", "probe", "cleanup"]
    assert (tmp_path / "caas-preflight-probe.json").exists()

    events.unlink()
    dns_failed = run_bash(
        tmp_path,
        script.replace("caas_assisted_service_access_preflight\n", "if caas_assisted_service_access_preflight; then exit 20; fi\n"),
        {"DHCP_RC": "1"},
    )
    assert dns_failed.returncode == 0, dns_failed.stderr
    assert events.read_text().splitlines() == [
        "hub-forwarding",
        "probe",
        "cleanup",
        "dhcp-dns",
    ]
    assert not (tmp_path / "caas-preflight-probe.json").exists()

    events.unlink()
    hub_failed = run_bash(
        tmp_path,
        script.replace("caas_assisted_service_access_preflight\n", "if caas_assisted_service_access_preflight; then exit 20; fi\n"),
        {"HUB_FORWARDING_RC": "1"},
    )
    assert hub_failed.returncode == 0, hub_failed.stderr
    assert events.read_text().splitlines() == ["hub-forwarding"]
    assert not (tmp_path / "caas-preflight-probe.json").exists()


def test_caas_preflight_cleanup_detaches_and_restores_port_after_probe_failure(tmp_path):
    cleanup = (
        function_block("caas_preflight_probe_state_value", "caas_preflight_log")
        + "\n"
        + function_block("caas_preflight_cleanup_probe", "caas_assisted_service_access_preflight")
    )
    events = tmp_path / "events"
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    docker = bin_dir / "docker"
    docker.write_text(
        "#!/bin/sh\n"
        'printf "docker %s\\n" "$*" >>"$EVENTS"\n'
        "exit 0\n"
    )
    docker.chmod(0o755)
    sudo = bin_dir / "sudo"
    sudo.write_text(
        "#!/bin/sh\n"
        'printf "sudo %s\\n" "$*" >>"$EVENTS"\n'
        "exit 0\n"
    )
    sudo.chmod(0o755)
    state = tmp_path / "probe.json"
    state.write_text(
        json.dumps(
            {
                "container": "preflight-container",
                "link": "cp-abc",
                "api_id": "api-1",
                "attachment_uid": "attachment-uid-1",
                "subnet_id": "subnet-1",
                "mac": "52:54:00:11:22:33",
            }
        )
    )
    script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
STATE={shlex.quote(str(state))}
{cleanup}
caas_preflight_offboard_probe() {{
    printf 'offboard %s\\n' "$2" >>"$EVENTS"
    return "${{OFFBOARD_RC:-0}}"
}}
caas_preflight_assert_switch_port_restored() {{
    printf 'port\\n' >>"$EVENTS"
    return "${{PORT_RC:-0}}"
}}
caas_preflight_cleanup_probe "$STATE"
"""
    env = {
        "PATH": f"{bin_dir}:{os.environ['PATH']}",
        "EVENTS": str(events),
    }
    result = run_bash(tmp_path, script, env)
    assert result.returncode == 0, result.stderr
    lines = events.read_text().splitlines()
    assert "offboard api-1" in lines
    assert "port" in lines
    assert any(line.startswith("docker rm -f preflight-container") for line in lines)
    assert any(line.startswith("sudo ip link delete dev cp-abc") for line in lines)
    assert lines.index("offboard api-1") < next(
        index for index, line in enumerate(lines) if line.startswith("docker rm -f")
    )

    events.unlink()
    failed = run_bash(
        tmp_path,
        script.replace(
            'caas_preflight_cleanup_probe "$STATE"\n',
            'if caas_preflight_cleanup_probe "$STATE"; then exit 20; fi\n',
        ),
        {**env, "OFFBOARD_RC": "1", "PORT_RC": "1"},
    )
    assert failed.returncode == 0, failed.stderr
    failed_lines = events.read_text().splitlines()
    assert "offboard api-1" in failed_lines
    assert "port" in failed_lines
    assert any(line.startswith("docker rm -f preflight-container") for line in failed_lines)
    assert any(line.startswith("sudo ip link delete dev cp-abc") for line in failed_lines)


def test_caas_edge_proxy_reuses_matching_config_and_restarts_when_settings_change(tmp_path):
    helper = function_block("caas_preflight_stop_edge_proxy", "caas_preflight_stop_tenant_dns")
    state_dir = tmp_path / "edge"
    state_dir.mkdir()
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    sudo_log = tmp_path / "sudo.log"
    sudo = bin_dir / "sudo"
    sudo.write_text(
        "#!/bin/sh\n"
        'printf "%s\\n" "$*" >>"$SUDO_LOG"\n'
        "exit 1\n"
    )
    sudo.chmod(0o755)
    docker = bin_dir / "docker"
    docker.write_text("#!/bin/sh\nprintf '12345\\n'\n")
    docker.chmod(0o755)
    script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ :; }}
{helper}
sleep() {{ :; }}
bmaas_process_running() {{ kill -0 "$1" 2>/dev/null; }}
caas_preflight_write_edge_proxy_script() {{
    printf '#!/usr/bin/env python3\\n' >"$1"
    chmod 700 "$1"
}}
CAAS_ASSISTED_EDGE_STATE_DIR={shlex.quote(str(state_dir))}
CAAS_ASSISTED_EDGE_PORT=443
CONTAINERLAB_UPSTREAM_ROUTER=router-container
{helper}
proxy_script="$CAAS_ASSISTED_EDGE_STATE_DIR/caas-assisted-edge-proxy.py"
caas_preflight_write_edge_proxy_script "$proxy_script"
sha="$(sha256sum "$proxy_script" | awk '{{print $1}}')"
jq -cn --arg listen_host 192.0.2.2 --arg listen_port 443 \\
    --arg allow_source 198.18.0.1 --arg allow_sni assisted.example.test \\
    --arg target_host 192.168.184.10 --arg target_port 443 \\
    --arg script_sha "$sha" \\
    '{{listen_host:$listen_host, listen_port:($listen_port|tonumber),
      allow_source:$allow_source, allow_sni:[$allow_sni],
      target_host:$target_host, target_port:($target_port|tonumber),
      script_sha:$script_sha}}' \\
    >"$CAAS_ASSISTED_EDGE_STATE_DIR/caas-assisted-edge.config.json"
python3 -c 'import time; time.sleep(30)' "$proxy_script" &
live_pid=$!
echo "$live_pid" >"$CAAS_ASSISTED_EDGE_STATE_DIR/caas-assisted-edge.pid"
sleep 0.2
caas_preflight_ensure_edge_proxy 192.0.2.2 198.18.0.1 assisted.example.test 192.168.184.10 443
if caas_preflight_ensure_edge_proxy 192.0.2.2 198.18.0.1 other.example.test 192.168.184.10 443; then
    kill "$live_pid" 2>/dev/null || true
    exit 20
fi
kill "$live_pid" 2>/dev/null || true
wait "$live_pid" 2>/dev/null || true
"""
    result = run_bash(
        tmp_path,
        script,
        {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "SUDO_LOG": str(sudo_log),
        },
    )
    assert result.returncode == 0, result.stderr
    invocations = sudo_log.read_text()
    assert invocations.count("nsenter") == 1
    assert "other.example.test" in invocations


def test_caas_preflight_lease_validation_checks_physical_range(tmp_path):
    helper = function_block("caas_preflight_validate_lease", "caas_preflight_query_provider_lease")
    subnet = tmp_path / "subnet.json"
    subnet.write_text(
        json.dumps(
            {
                "resource": {"spec": {"ipv4Cidr": "10.200.0.0/20"}},
                "ipam": {
                    "gateway_ipv4": "10.200.0.1",
                    "physical_ipv4_cidrs": ["10.200.0.0/21", "10.200.8.0/22"],
                    "lb_vip_ipv4_cidrs": ["10.200.12.0/22"],
                },
            }
        )
    )
    mac = "52:54:00:bb:cc:ab"
    good = tmp_path / "good.json"
    good.write_text(
        json.dumps(
            {
                "address": "10.200.0.2",
                "netmask": "255.255.240.0",
                "router": "10.200.0.1",
                "dns": "192.168.184.2",
                "mac": mac,
            }
        )
    )
    bad = tmp_path / "bad.json"
    bad.write_text(
        json.dumps(
            {
                "address": "10.200.12.2",
                "netmask": "255.255.240.0",
                "router": "10.200.0.1",
                "dns": "192.168.184.2",
                "mac": mac,
            }
        )
    )
    bad_dns = tmp_path / "bad-dns.json"
    bad_dns.write_text(
        json.dumps(
            {
                "address": "10.200.0.2",
                "netmask": "255.255.240.0",
                "router": "10.200.0.1",
                "dns": "",
                "mac": mac,
            }
        )
    )
    script = f"""
set -euo pipefail
{helper}
caas_preflight_validate_lease {shlex.quote(str(good))} {shlex.quote(str(subnet))} {mac} 192.168.184.2
if caas_preflight_validate_lease {shlex.quote(str(bad))} {shlex.quote(str(subnet))} {mac} 192.168.184.2 2>/dev/null; then
    echo unexpected >&2
    exit 20
fi
if caas_preflight_validate_lease {shlex.quote(str(bad_dns))} {shlex.quote(str(subnet))} {mac} 192.168.184.2 2>/dev/null; then
    echo unexpected >&2
    exit 20
fi
"""
    result = run_bash(tmp_path, script)
    assert result.returncode == 0, result.stderr


def test_caas_preflight_dhcp_dns_is_added_and_reused(tmp_path):
    helper = function_block("caas_preflight_tenant_dhcp_identity", "caas_preflight_assisted_service_host")
    state_db = tmp_path / "state.sqlite3"
    connection = sqlite3.connect(state_db)
    connection.execute(
        "CREATE TABLE subnets (uid TEXT, virtual_network_uid TEXT, vlan_interface TEXT)"
    )
    connection.execute(
        "INSERT INTO subnets VALUES (?, ?, ?)",
        ("subnet-1", "vn-1", "s4cf14698dc32"),
    )
    connection.commit()
    connection.close()
    config_root = tmp_path / "dhcp"
    config_dir = config_root / "vn-1"
    config_dir.mkdir(parents=True)
    config = config_dir / "dnsmasq.conf"
    config.write_text(
        "port=0\n"
        "interface=s4cf14698dc32\n"
        "dhcp-range=set:s4cf14698dc32,10.200.0.0,static,255.255.240.0,12h\n"
        "dhcp-option=tag:s4cf14698dc32,option:router,10.200.0.1\n"
    )
    config.chmod(0o600)
    events = tmp_path / "events"
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    dnsmasq = bin_dir / "dnsmasq"
    dnsmasq.write_text("#!/bin/sh\nexit 0\n")
    dnsmasq.chmod(0o755)
    script = f"""
set -euo pipefail
{helper}
CONTAINERLAB_NET_NODE=netnode
FABRIC_DNS_SERVER=192.168.184.2
AGENTLESS_NET_STATE_FILE={shlex.quote(str(state_db))}
CAAS_TENANT_DHCP_CONFIG_ROOT={shlex.quote(str(config_root))}
EVENTS={shlex.quote(str(events))}
docker() {{
    printf '%s\\n' "$*" >>"$EVENTS"
    if [[ "$1" == exec && "$2" == -i && "$3" == "$CONTAINERLAB_NET_NODE" \\
        && "$4" == python3 && "$5" == - ]]; then
        shift 4
        python3 "$@"
        return
    fi
    if [[ "$1" == exec && "$2" == "$CONTAINERLAB_NET_NODE" && "$3" == supervisorctl ]]; then
        if [[ "$*" == *" status "* ]]; then
            printf '%s RUNNING pid 1\\n' "${{@: -1}}"
        fi
        return 0
    fi
    if [[ "$1" == exec && "$2" == "$CONTAINERLAB_NET_NODE" && "$3" == grep ]]; then
        shift 2
        "$@"
        return
    fi
    return 1
}}
caas_preflight_ensure_tenant_dhcp_dns subnet-1 192.168.184.2
caas_preflight_ensure_tenant_dhcp_dns subnet-1 192.168.184.2
if caas_preflight_ensure_tenant_dhcp_dns subnet-1 not-an-address 2>/dev/null; then
    exit 20
fi
if caas_preflight_ensure_tenant_dhcp_dns missing-subnet 192.168.184.2 2>/dev/null; then
    exit 20
fi
"""
    result = run_bash(
        tmp_path,
        script,
        {"PATH": f"{bin_dir}:{os.environ['PATH']}"},
    )
    assert result.returncode == 0, result.stderr
    lines = config.read_text().splitlines()
    assert "dhcp-option=tag:s4cf14698dc32,option:dns-server,192.168.184.2" in lines
    assert config.stat().st_mode & 0o777 == 0o600
    invocations = events.read_text().splitlines()
    assert sum(
        "supervisorctl -c /etc/agentless-net/supervisord.conf restart agentless-dhcp-vn-1" in line
        for line in invocations
    ) == 1


def test_caas_preflight_ensure_hub_ipv4_forwarding_enables_and_reuses(tmp_path):
    helper = function_block(
        "caas_preflight_ensure_hub_ipv4_forwarding",
        "caas_preflight_tenant_namespace",
    )
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    oc_log = tmp_path / "oc.log"
    state = tmp_path / "hub-forwarding"
    oc = bin_dir / "oc"
    oc.write_text(
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        "args = sys.argv[1:]\n"
        "open(os.environ['OC_LOG'], 'a').write(' '.join(args) + '\\n')\n"
        "if args[:2] == ['get', 'nodes']:\n"
        "    mode = os.environ.get('NODE_MODE', 'one')\n"
        "    nodes = [] if mode == 'none' else [\n"
        "        {'metadata': {'name': 'hub-0'},\n"
        "         'status': {'conditions': [{'type': 'Ready', 'status': 'True'}]}}\n"
        "    ]\n"
        "    if mode == 'two':\n"
        "        nodes = nodes * 2\n"
        "    print(json.dumps({'items': nodes}))\n"
        "    raise SystemExit(0)\n"
        "if args[:2] == ['debug', 'node/hub-0']:\n"
        "    path = os.environ['HUB_STATE']\n"
        "    value = open(path).read().strip() if os.path.exists(path) else '0'\n"
        "    changed = 0\n"
        "    if value == '0':\n"
        "        value = '1'\n"
        "        open(path, 'w').write('1')\n"
        "        changed = 1\n"
        "    print(f'OSAC-HUB-IPV4-FORWARDING={value} CHANGED={changed}')\n"
        "    raise SystemExit(0)\n"
        "raise SystemExit(1)\n"
    )
    oc.chmod(0o755)
    script = f"""
set -euo pipefail
info() {{ printf '%s\\n' "$*"; }}
{helper}
caas_preflight_ensure_hub_ipv4_forwarding
caas_preflight_ensure_hub_ipv4_forwarding
export NODE_MODE=none
if caas_preflight_ensure_hub_ipv4_forwarding 2>/dev/null; then
    exit 20
fi
export NODE_MODE=two
if caas_preflight_ensure_hub_ipv4_forwarding 2>/dev/null; then
    exit 20
fi
"""
    result = run_bash(
        tmp_path,
        script,
        {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "OC_LOG": str(oc_log),
            "HUB_STATE": str(state),
        },
    )
    assert result.returncode == 0, result.stderr
    assert state.read_text() == "1"
    assert result.stdout.splitlines() == [
        "Enabled IPv4 forwarding on hub node hub-0.",
        "Reusing hub node hub-0 with IPv4 forwarding enabled.",
    ]
    calls = oc_log.read_text()
    assert calls.count("debug node/hub-0 ") == 2
    assert calls.count("sysctl -w net.ipv4.ip_forward=1") == 2


def test_caas_preflight_hub_external_ip_hairpin_is_scoped_and_idempotent(tmp_path):
    helper = function_block(
        "caas_preflight_ensure_hub_external_ip_hairpin",
        "caas_preflight_assisted_service_host",
    )
    events = tmp_path / "events"
    ipt_log = tmp_path / "iptables.log"
    ipt_state = tmp_path / "iptables-state.json"
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    iptables = bin_dir / "iptables"
    iptables.write_text(
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        "args = sys.argv[1:]\n"
        "open(os.environ['IPT_LOG'], 'a').write(' '.join(args) + '\\n')\n"
        "path = os.environ['IPT_STATE']\n"
        "state = json.load(open(path)) if os.path.exists(path) else {}\n"
        "if args[:2] == ['-t', 'nat']:\n"
        "    args = args[2:]\n"
        "def save():\n"
        "    json.dump(state, open(path, 'w'))\n"
        "if args[0] == '-S':\n"
        "    chain = args[1]\n"
        "    for rule in state.get(chain, []):\n"
        "        print('-A ' + chain + ' ' + ' '.join(rule))\n"
        "elif args[0] == '-C':\n"
        "    chain, rule = args[1], args[2:]\n"
        "    sys.exit(0 if rule in state.get(chain, []) else 1)\n"
        "elif args[0] == '-D':\n"
        "    chain, rule = args[1], args[2:]\n"
        "    state[chain] = [item for item in state.get(chain, []) if item != rule]\n"
        "    save()\n"
        "elif args[0] == '-I':\n"
        "    chain, rule = args[1], args[3:]\n"
        "    state.setdefault(chain, []).insert(0, rule)\n"
        "    save()\n"
        "else:\n"
        "    sys.exit(2)\n"
    )
    iptables.chmod(0o755)
    script = f"""
set -euo pipefail
CONTAINERLAB_NET_NODE=netnode
FABRIC_HUB_ADDRESS=192.168.184.10
HUB_PRIMARY_ADDRESS=192.168.162.10
FABRIC_NETNODE_ADDRESS=192.168.184.2
EVENTS={shlex.quote(str(events))}
{helper}
docker() {{
    printf '%s\\n' "$*" >>"$EVENTS"
    if [[ "$1" == exec && "$2" == -i && "$3" == "$CONTAINERLAB_NET_NODE" \\
        && "$4" == python3 && "$5" == - ]]; then
        shift 4
        python3 "$@"
        return
    fi
    return 1
}}
caas_preflight_ensure_hub_external_ip_hairpin 198.18.0.2 192.168.184.240
caas_preflight_ensure_hub_external_ip_hairpin 198.18.0.2 192.168.184.240
caas_preflight_ensure_hub_external_ip_hairpin 198.18.0.3 192.168.184.241
if caas_preflight_ensure_hub_external_ip_hairpin bad 192.168.184.240 2>/dev/null; then
    echo unexpected >&2
    exit 20
fi
"""
    result = run_bash(
        tmp_path,
        script,
        {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "IPT_LOG": str(ipt_log),
            "IPT_STATE": str(ipt_state),
        },
    )
    assert result.returncode == 0, result.stderr
    state = json.loads(ipt_state.read_text())
    assert sum(
        "192.168.184.10/32" in " ".join(rule) and "198.18.0.3/32" in " ".join(rule)
        for rule in state["PREROUTING"]
    ) == 1
    assert sum(
        "192.168.162.10/32" in " ".join(rule) and "198.18.0.3/32" in " ".join(rule)
        for rule in state["PREROUTING"]
    ) == 1
    assert all(
        "192.168.184.241" in " ".join(rule)
        for rule in state["PREROUTING"]
    )
    assert all(
        "192.168.184.2" in " ".join(rule) and "192.168.184.241/32" in " ".join(rule)
        for rule in state["POSTROUTING"]
    )
    calls = ipt_log.read_text().splitlines()
    # First call inserts four rules, second is a no-op, third replaces four.
    assert sum(" -I " in f" {line} " for line in calls) == 8
    assert sum(" -D " in f" {line} " for line in calls) == 4


def test_caas_runner_reconciles_hub_api_hairpin_from_cluster_endpoints(tmp_path):
    result = run_caas_library(
        """
caas_cluster_order_json() {
    printf '{"status":{"apiEndpoint":"192.168.184.240"}}'
}
caas_automatic_external_ip() {
    printf '{"status":{"address":"198.18.0.2"}}'
}
caas_preflight_ensure_hub_external_ip_hairpin() {
    printf 'hairpin %s %s\\n' "$1" "$2"
}
caas_ensure_hub_api_hairpin
"""
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout == "hairpin 198.18.0.2 192.168.184.240\n"


def test_caas_preflight_tenant_ingress_hairpin_snat_is_idempotent(tmp_path):
    helper = function_block(
        "caas_preflight_ensure_tenant_ingress_hairpin",
        "caas_preflight_ensure_hub_ingress_hairpin",
    )
    events = tmp_path / "events"
    ipt_log = tmp_path / "iptables.log"
    ipt_state = tmp_path / "iptables-state.json"
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    ip_log = tmp_path / "ip.log"
    ip = bin_dir / "ip"
    ip.write_text(
        "#!/bin/sh\n"
        'printf "%s\\n" "$*" >>"$IP_LOG"\n'
        'if [ "$1" = netns ] && [ "$2" = exec ]; then\n'
        '    shift 3\n'
        '    exec "$@"\n'
        "fi\n"
        "exit 2\n"
    )
    ip.chmod(0o755)
    iptables = bin_dir / "iptables"
    iptables.write_text(
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        "args = sys.argv[1:]\n"
        "open(os.environ['IPT_LOG'], 'a').write(' '.join(args) + '\\n')\n"
        "path = os.environ['IPT_STATE']\n"
        "state = json.load(open(path)) if os.path.exists(path) else {}\n"
        "if args[:2] == ['-t', 'nat']:\n"
        "    args = args[2:]\n"
        "def save():\n"
        "    json.dump(state, open(path, 'w'))\n"
        "if args[0] == '-S':\n"
        "    chain = args[1]\n"
        "    for rule in state.get(chain, []):\n"
        "        print('-A ' + chain + ' ' + ' '.join(rule))\n"
        "elif args[0] == '-C':\n"
        "    chain, rule = args[1], args[2:]\n"
        "    sys.exit(0 if rule in state.get(chain, []) else 1)\n"
        "elif args[0] == '-D':\n"
        "    chain, rule = args[1], args[2:]\n"
        "    state[chain] = [item for item in state.get(chain, []) if item != rule]\n"
        "    save()\n"
        "elif args[0] == '-I':\n"
        "    chain, rule = args[1], args[3:]\n"
        "    state.setdefault(chain, []).insert(0, rule)\n"
        "    save()\n"
        "else:\n"
        "    sys.exit(2)\n"
    )
    iptables.chmod(0o755)
    script = f"""
set -euo pipefail
CONTAINERLAB_NET_NODE=netnode
EVENTS={shlex.quote(str(events))}
{helper}
caas_preflight_tenant_dhcp_identity() {{ printf 'vn-1\\ns4cf14698dc32\\n'; }}
caas_preflight_tenant_namespace() {{ printf 'tenantns\\n'; }}
docker() {{
    printf '%s\\n' "$*" >>"$EVENTS"
    if [[ "$1" == exec && "$2" == -i && "$3" == "$CONTAINERLAB_NET_NODE" \\
        && "$4" == python3 && "$5" == - ]]; then
        shift 4
        python3 "$@"
        return
    fi
    return 1
}}
caas_preflight_ensure_tenant_ingress_hairpin subnet-1 10.200.12.0 10.200.0.1 10.200.0.0/20
caas_preflight_ensure_tenant_ingress_hairpin subnet-1 10.200.12.0 10.200.0.1 10.200.0.0/20
caas_preflight_ensure_tenant_ingress_hairpin subnet-1 10.200.12.5 10.200.0.1 10.200.0.0/20
"""
    result = run_bash(
        tmp_path,
        script,
        {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "IPT_LOG": str(ipt_log),
            "IPT_STATE": str(ipt_state),
            "IP_LOG": str(ip_log),
        },
    )
    assert result.returncode == 0, result.stderr
    state = json.loads(ipt_state.read_text())
    assert len(state["POSTROUTING"]) == 1
    rule = " ".join(state["POSTROUTING"][0])
    assert "-s 10.200.0.0/20" in rule
    assert "-d 10.200.12.5/32" in rule
    assert "-o s4cf14698dc32" in rule
    assert "osac-caas-tenant-ingress-hairpin" in rule
    assert "-j SNAT --to-source 10.200.0.1" in rule
    calls = ipt_log.read_text().splitlines()
    assert sum(" -I POSTROUTING " in f" {line} " for line in calls) == 2
    assert sum(" -D POSTROUTING " in f" {line} " for line in calls) == 1


def test_caas_preflight_hub_ingress_hairpin_bounces_hub_traffic_safely(tmp_path):
    helper = function_block(
        "caas_preflight_ensure_hub_ingress_hairpin",
        "caas_preflight_assisted_service_host",
    )
    events = tmp_path / "events"
    ipt_log = tmp_path / "iptables.log"
    ipt_state = tmp_path / "iptables-state.json"
    ip_log = tmp_path / "ip.log"
    ip_state = tmp_path / "ip-state.json"
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    ip = bin_dir / "ip"
    ip.write_text(
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        "args = sys.argv[1:]\n"
        "open(os.environ['IP_LOG'], 'a').write(' '.join(args) + '\\n')\n"
        "path = os.environ['IP_STATE']\n"
        "state = json.load(open(path)) if os.path.exists(path) else {'rules': {}}\n"
        "def save():\n"
        "    json.dump(state, open(path, 'w'))\n"
        "if args[:2] == ['rule', 'show']:\n"
        "    for pref, rule in sorted(state['rules'].items()):\n"
        "        print(pref + ': ' + rule)\n"
        "elif args[:2] == ['rule', 'add']:\n"
        "    pref = args[args.index('pref') + 1]\n"
        "    rest = args[2:]\n"
        "    index = rest.index('pref')\n"
        "    rest = rest[:index] + rest[index + 2:]\n"
        "    state['rules'][pref] = ' '.join(rest)\n"
        "    save()\n"
        "elif args[:2] == ['rule', 'del']:\n"
        "    pref = args[args.index('pref') + 1]\n"
        "    state['rules'].pop(pref, None)\n"
        "    save()\n"
        "elif args[:2] == ['route', 'replace']:\n"
        "    state.setdefault('routes', []).append(' '.join(args))\n"
        "    tokens = args[2:]\n"
        "    table = ''\n"
        "    if 'table' in tokens:\n"
        "        index = tokens.index('table')\n"
        "        table = tokens[index + 1]\n"
        "        tokens = tokens[:index] + tokens[index + 2:]\n"
        "    if table:\n"
        "        state.setdefault('route_tables', {})[table] = ' '.join(tokens)\n"
        "    save()\n"
        "elif args[:2] == ['route', 'show']:\n"
        "    table = args[args.index('table') + 1] if 'table' in args else ''\n"
        "    line = state.get('route_tables', {}).get(table)\n"
        "    if line:\n"
        "        print(line)\n"
        "    else:\n"
        "        sys.exit(1)\n"
        "else:\n"
        "    sys.exit(2)\n"
    )
    ip.chmod(0o755)
    iptables = bin_dir / "iptables"
    iptables.write_text(
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        "args = sys.argv[1:]\n"
        "open(os.environ['IPT_LOG'], 'a').write(' '.join(args) + '\\n')\n"
        "path = os.environ['IPT_STATE']\n"
        "state = json.load(open(path)) if os.path.exists(path) else {}\n"
        "if args[:2] == ['-t', 'nat']:\n"
        "    args = args[2:]\n"
        "def save():\n"
        "    json.dump(state, open(path, 'w'))\n"
        "if args[0] == '-S':\n"
        "    for rule in state.get(args[1], []):\n"
        "        print('-A ' + args[1] + ' ' + ' '.join(rule))\n"
        "elif args[0] == '-C':\n"
        "    sys.exit(0 if args[2:] in state.get(args[1], []) else 1)\n"
        "elif args[0] == '-D':\n"
        "    state[args[1]] = [r for r in state.get(args[1], []) if r != args[2:]]\n"
        "    save()\n"
        "elif args[0] == '-I':\n"
        "    state.setdefault(args[1], []).insert(0, args[3:])\n"
        "    save()\n"
        "else:\n"
        "    sys.exit(2)\n"
    )
    iptables.chmod(0o755)
    script = f"""
set -euo pipefail
CONTAINERLAB_NET_NODE=netnode
CONTAINERLAB_UPSTREAM_ROUTER=router
FABRIC_HUB_ADDRESS=192.168.184.10
HUB_PRIMARY_ADDRESS=192.168.162.10
CAAS_PROBE_NODE_ADDRESS=192.0.2.1
CAAS_PROBE_CLIENT_ADDRESS=192.0.2.2
CAAS_PROBE_CLIENT_INTERFACE=eth1
CAAS_PROBE_UPLINK_INTERFACE=eth2
EVENTS={shlex.quote(str(events))}
{helper}
docker() {{
    printf '%s\\n' "$*" >>"$EVENTS"
    if [[ "$1" == exec && "$2" == -i && "$3" == "$CONTAINERLAB_NET_NODE" \\
        && "$4" == python3 && "$5" == - ]]; then
        shift 4
        python3 "$@"
        return
    fi
    if [[ "$1" == exec && "$2" == "$CONTAINERLAB_UPSTREAM_ROUTER" && "$3" == ip ]]; then
        shift 3
        ip "$@"
        return
    fi
    return 1
}}
caas_preflight_ensure_hub_ingress_hairpin 198.18.0.3 osacvn1234h
caas_preflight_ensure_hub_ingress_hairpin 198.18.0.3 osacvn1234h
caas_preflight_ensure_hub_ingress_hairpin 198.18.0.4 osacvn1234h
"""
    result = run_bash(
        tmp_path,
        script,
        {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "EVENTS": str(events),
            "IPT_LOG": str(ipt_log),
            "IPT_STATE": str(ipt_state),
            "IP_LOG": str(ip_log),
            "IP_STATE": str(ip_state),
        },
    )
    assert result.returncode == 0, result.stderr
    ipt_state_value = json.loads(ipt_state.read_text())
    assert len(ipt_state_value["POSTROUTING"]) == 2
    nat_rules = " ".join(" ".join(rule) for rule in ipt_state_value["POSTROUTING"])
    assert "192.168.184.10/32" in nat_rules
    assert "192.168.162.10/32" in nat_rules
    assert "198.18.0.4/32" in nat_rules
    assert "osac-caas-hub-ingress-bypass" in nat_rules
    ip_state_value = json.loads(ip_state.read_text())
    assert sorted(ip_state_value["rules"].keys()) == ["1890", "1891", "1892"]
    rules = " ".join(ip_state_value["rules"].values())
    assert "iif eth1 from 192.168.184.10/32 to 198.18.0.4/32" in rules
    assert "iif eth1 from 192.168.162.10/32 to 198.18.0.4/32" in rules
    assert "iif osacvn1234h from 198.18.0.4/32" in rules
    assert any(
        "route replace default via 192.0.2.2 dev eth2 table 189" in route
        for route in ip_state_value["routes"]
    )
    ip_calls = ip_log.read_text().splitlines()
    assert "route replace 192.168.184.10/32 via 192.0.2.1 dev eth1" in ip_calls
    assert "route replace 192.168.162.10/32 via 192.0.2.1 dev eth1" in ip_calls
    assert sum(line.startswith("rule add ") for line in ip_calls) == 6
    ipt_calls = ipt_log.read_text().splitlines()
    assert sum(" -I POSTROUTING " in f" {line} " for line in ipt_calls) == 4
    assert sum(" -D POSTROUTING " in f" {line} " for line in ipt_calls) == 2


def test_caas_runner_publishes_all_admitted_hosted_control_plane_routes(tmp_path):
    result = run_caas_library(
        """
export CAAS_ASSISTED_EDGE_STATE_DIR="$TEMP_DIR"
mkdir -p "$CAAS_ASSISTED_EDGE_STATE_DIR"
printf '{}\\n' >"$CAAS_ASSISTED_EDGE_STATE_DIR/caas-assisted-edge.state.json"
caas_cluster_order_json() {
    printf '{"status":{"clusterReference":{"namespace":"tenant-a","hostedClusterName":"hc-a"}}}'
}
oc() {
    if [[ "$1" == get && "$2" == hostedcluster ]]; then
        printf '{"status":{"ignitionEndpoint":"ignition.example.test"}}'
        return 0
    fi
    if [[ "$1" == get && "$2" == routes ]]; then
        printf '%s\\n' '{"items":[
          {"spec":{"host":"oauth.example.test"},"status":{"ingress":[{"conditions":[{"type":"Admitted","status":"True"}]}]}},
          {"spec":{"host":"konnectivity.example.test"},"status":{"ingress":[{"conditions":[{"type":"Admitted","status":"True"}]}]}},
          {"spec":{"host":"denied.example.test"},"status":{"ingress":[{"conditions":[{"type":"Admitted","status":"False"}]}]}}
        ]}'
        return 0
    fi
    return 1
}
caas_assisted_service_publish_hub_host() {
    printf 'pub %s\\n' "$1"
}
caas_publish_management_route_hosts
""",
        {"TEMP_DIR": str(tmp_path)},
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == [
        "pub ignition.example.test",
        "pub konnectivity.example.test",
        "pub oauth.example.test",
    ]


def test_caas_preflight_host_client_snat_is_scoped_and_idempotent(tmp_path):
    helper = function_block(
        "caas_preflight_ensure_host_client_snat",
        "caas_preflight_assisted_service_host",
    )
    events = tmp_path / "events"
    ipt_log = tmp_path / "iptables.log"
    ipt_state = tmp_path / "iptables-state.json"
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    iptables = bin_dir / "iptables"
    iptables.write_text(
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        "args = sys.argv[1:]\n"
        "open(os.environ['IPT_LOG'], 'a').write(' '.join(args) + '\\n')\n"
        "path = os.environ['IPT_STATE']\n"
        "state = json.load(open(path)) if os.path.exists(path) else {}\n"
        "if args[:2] == ['-t', 'nat']:\n"
        "    args = args[2:]\n"
        "def save():\n"
        "    json.dump(state, open(path, 'w'))\n"
        "if args[0] == '-C':\n"
        "    sys.exit(0 if args[2:] in state.get(args[1], []) else 1)\n"
        "elif args[0] == '-I':\n"
        "    state.setdefault(args[1], []).insert(0, args[3:])\n"
        "    save()\n"
        "else:\n"
        "    sys.exit(2)\n"
    )
    iptables.chmod(0o755)
    script = f"""
set -euo pipefail
CONTAINERLAB_UPSTREAM_ROUTER=router
LAB_EDGE_SUBNET=192.168.186.0/24
CAAS_PROBE_CLIENT_ADDRESS=192.0.2.2
CAAS_PROBE_CLIENT_INTERFACE=eth1
EVENTS={shlex.quote(str(events))}
{helper}
docker() {{
    printf '%s\\n' "$*" >>"$EVENTS"
    if [[ "$1" == inspect ]]; then
        printf '4321\\n'
        return 0
    fi
    return 1
}}
sudo() {{
    printf '%s\\n' "$*" >>"$EVENTS"
    "$@"
}}
nsenter() {{
    while [[ "$1" != -n ]]; do shift; done
    shift
    "$@"
}}
caas_preflight_ensure_host_client_snat 198.18.0.0/24
caas_preflight_ensure_host_client_snat 198.18.0.0/24
if caas_preflight_ensure_host_client_snat not-a-cidr 2>/dev/null; then
    exit 20
fi
"""
    result = run_bash(
        tmp_path,
        script,
        {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "IPT_LOG": str(ipt_log),
            "IPT_STATE": str(ipt_state),
        },
    )
    assert result.returncode == 0, result.stderr
    state = json.loads(ipt_state.read_text())
    assert len(state["POSTROUTING"]) == 1
    rule = " ".join(state["POSTROUTING"][0])
    assert "-s 192.168.186.0/24" in rule
    assert "-d 198.18.0.0/24" in rule
    assert "-o eth1" in rule
    assert "osac-caas-host-client-snat" in rule
    assert "-j SNAT --to-source 192.0.2.2" in rule
    calls = ipt_log.read_text().splitlines()
    assert sum(" -I POSTROUTING " in f" {line} " for line in calls) == 1


def test_caas_preflight_tenant_api_bridge_orchestrates_proxy_dnat_and_dns(tmp_path):
    helper = function_block(
        "caas_preflight_ensure_tenant_api_bridge",
        "caas_preflight_cleanup_tenant_api_bridge",
    )
    script = f"""
set -euo pipefail
{helper}
caas_preflight_ensure_tenant_api_proxy() {{ printf 'proxy %s\\n' "$*"; }}
caas_preflight_ensure_tenant_api_dnat() {{ printf 'dnat %s\\n' "$*"; }}
caas_preflight_ensure_tenant_dns_record() {{ printf 'dns %s\\n' "$*"; }}
caas_preflight_ensure_tenant_api_bridge subnet-1 198.18.0.2 api.example.test \\
    api-int.example.test 192.168.184.240 6443
"""
    result = run_bash(tmp_path, script)
    assert result.returncode == 0, result.stderr
    assert result.stdout.splitlines() == [
        "proxy 192.168.184.240 6443",
        "dnat subnet-1 198.18.0.2 6443",
        "dns api.example.test 198.18.0.2",
        "dns api-int.example.test 198.18.0.2",
    ]


def test_caas_runner_prepares_and_cleans_teardown_api_bridge() -> None:
    runner = (REPO_ROOT / "vlan-e2e-caas.sh").read_text()
    start = runner.index("\ncaas_delete_cluster() {") + 1
    end = runner.index("\n}\n", start)
    block = runner[start:end]
    assert "caas_prepare_cluster_teardown_bridge" in block
    assert block.index("caas_prepare_cluster_teardown_bridge") < block.index(
        "caas_cli delete cluster"
    )
    assert block.index("caas_wait_for_cluster_removal") < block.index(
        "caas_preflight_cleanup_tenant_api_bridge"
    )
    assert "assisted-image-service" in runner
    assert "caas_preflight_cleanup_tenant_api_bridge" in function_block(
        "caas_assisted_service_access_preflight",
        "assert_fabric_isolation",
    )


def test_caas_preflight_tenant_dns_reuse_reapplies_redirect_rules_idempotently(tmp_path):
    helper = function_block("caas_preflight_stop_tenant_dns", "caas_preflight_assert_backend")
    expected_conf = tmp_path / "expected.conf"
    expected_conf.write_text(
        "# OSAC CaaS tenant resolver for hub management endpoints\n"
        "port=5353\n"
        "listen-address=192.168.184.2\n"
        "bind-interfaces\n"
        "no-hosts\n"
        "no-resolv\n"
        "server=192.168.184.2#53\n"
        "host-record=assisted.example.test,192.0.2.2\n"
        "host-record=ignition.example.test,192.0.2.2\n"
        "pid-file=/run/osac-caas-tenant-dnsmasq.pid\n"
        "log-facility=/run/osac-caas-tenant-dnsmasq.log\n"
        "cache-size=0\n"
    )
    existing_rules = tmp_path / "rules.txt"
    existing_rules.write_text(
        "-A PREROUTING -i osacvn1234h -p tcp -m tcp --dport 53 "
        "-m comment --comment osac-caas-tenant-dns -j DNAT "
        "--to-destination 192.168.184.2:5353\n"
        "-A PREROUTING -i osacvn1234h -p udp -m udp --dport 53 "
        "-m comment --comment osac-caas-tenant-dns -j DNAT "
        "--to-destination 192.168.184.2:5353\n"
    )
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    docker_log = tmp_path / "docker.log"
    iptables_log = tmp_path / "iptables.log"
    docker = bin_dir / "docker"
    docker.write_text(
        f"#!{sys.executable}\n"
        "import os, sys\n"
        "args = sys.argv[1:]\n"
        "open(os.environ['DOCKER_LOG'], 'a').write(' '.join(args) + '\\n')\n"
        "if 'cat' in args:\n"
        "    sys.stdout.write(open(os.environ['EXPECTED_CONF']).read())\n"
        "    raise SystemExit(0)\n"
        "if 'python3' in args:\n"
        "    rest = args[args.index('python3') + 1:]\n"
        "    os.execv(sys.executable, [sys.executable, *rest])\n"
        "if any('nslookup' in arg for arg in args):\n"
        "    raise SystemExit(0)\n"
        "if any('pid=' in arg for arg in args):\n"
        "    raise SystemExit(0)\n"
        "raise SystemExit(0)\n"
    )
    docker.chmod(0o755)
    iptables = bin_dir / "iptables"
    iptables.write_text(
        "#!/bin/sh\n"
        'printf "%s\\n" "$*" >> "$IPT_LOG"\n'
        'case "$*" in\n'
        '  *"-S PREROUTING"*) cat "$IPT_RULES" ;;\n'
        "esac\n"
        "exit 0\n"
    )
    iptables.chmod(0o755)
    script = f"""
set -euo pipefail
die() {{ printf 'ERROR: %s\\n' "$*" >&2; exit 1; }}
info() {{ :; }}
CAAS_TENANT_DNS_PORT=5353
FABRIC_DNS_SERVER=192.168.184.2
FABRIC_HUB_ADDRESS=192.168.184.10
CONTAINERLAB_NET_NODE=netnode
{helper}
caas_preflight_ensure_tenant_dns assisted.example.test 192.0.2.2 osacvn1234h ignition.example.test
caas_preflight_ensure_tenant_dns assisted.example.test 192.0.2.2 osacvn1234h ignition.example.test
"""
    result = run_bash(
        tmp_path,
        script,
        {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "DOCKER_LOG": str(docker_log),
            "IPT_LOG": str(iptables_log),
            "IPT_RULES": str(existing_rules),
            "EXPECTED_CONF": str(expected_conf),
        },
    )
    assert result.returncode == 0, result.stderr
    docker_calls = docker_log.read_text()
    assert docker_calls.count("cat /etc/agentless-net/caas-tenant-dnsmasq.conf") == 2
    assert "exec -d " not in docker_calls
    iptables_calls = iptables_log.read_text().splitlines()
    deletions = [line for line in iptables_calls if " -D PREROUTING " in line]
    insertions = [line for line in iptables_calls if " -I PREROUTING " in line]
    assert len(deletions) == 4
    assert len(insertions) == 4
    assert all(" -d " not in line for line in insertions)
    assert sum(
        " -I PREROUTING 1 -i osacvn1234h -p tcp --dport 53 " in line
        for line in insertions
    ) == 2
    assert sum(
        " -I PREROUTING 1 -i osacvn1234h -p udp --dport 53 " in line
        for line in insertions
    ) == 2


def test_caas_publish_management_hub_host_updates_exact_proxy_and_dns_allowlists(tmp_path):
    helper = function_block("caas_preflight_write_edge_state", "caas_preflight_assert_backend")
    events = tmp_path / "events"
    state_dir = tmp_path / "edge-state"
    script = f"""
set -euo pipefail
info() {{ printf 'info %s\\n' "$*" >>"$EVENTS"; }}
CAAS_ASSISTED_EDGE_STATE_DIR={shlex.quote(str(state_dir))}
{helper}
caas_preflight_ensure_edge_proxy() {{
    printf 'edge %s\\n' "$*" >>"$EVENTS"
}}
caas_preflight_ensure_tenant_dns() {{
    printf 'dns %s\\n' "$*" >>"$EVENTS"
}}
caas_preflight_write_edge_state 192.0.2.2 198.18.0.1 assisted.example.test \\
    osacvn1234h 192.168.184.10 443 '[]'
caas_assisted_service_publish_hub_host 'Ignition.Example.Test.'
caas_assisted_service_publish_hub_host 'ignition.example.test'
caas_assisted_service_publish_hub_host 'other.example.test'
if caas_assisted_service_publish_hub_host 'bad/host.example.test' 2>/dev/null; then
    exit 20
fi
"""
    result = run_bash(tmp_path, script, {"EVENTS": str(events)})
    assert result.returncode == 0, result.stderr
    lines = events.read_text().splitlines()
    edge_calls = [line for line in lines if line.startswith("edge ")]
    dns_calls = [line for line in lines if line.startswith("dns ")]
    assert edge_calls == [
        "edge 192.0.2.2 198.18.0.1 assisted.example.test 192.168.184.10 443 ignition.example.test",
        "edge 192.0.2.2 198.18.0.1 assisted.example.test 192.168.184.10 443 "
        "ignition.example.test other.example.test",
    ]
    assert dns_calls == [
        "dns assisted.example.test 192.0.2.2 osacvn1234h ignition.example.test",
        "dns assisted.example.test 192.0.2.2 osacvn1234h ignition.example.test other.example.test",
    ]
    state = json.loads((state_dir / "caas-assisted-edge.state.json").read_text())
    assert state["extra_hosts"] == ["ignition.example.test", "other.example.test"]
