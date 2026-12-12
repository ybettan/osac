"""AgentlessNet ExternalIPAttachment Linux networking operations."""

from __future__ import annotations

import re
import shlex
from typing import Any

from ansible_collections.osac.templates.plugins.module_utils import agentless_net_network as network


class ExternalIPProviderError(network.NetworkCommandError):
    """An ExternalIPAttachment provider operation could not be verified."""


EXTERNAL_FORWARD_CHAIN = "OSAC-EXTERNAL"
SAFE_INTERFACE_NAME = re.compile(r"^[A-Za-z0-9_.-]{1,15}$")
OWNER_COMMENT = re.compile(
    r"^osac-eia:([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}):(in|out)$"
)


def _run(command: list[str], *, check: bool = True):
    try:
        return network.run_command(command, check=check)
    except network.NetworkCommandError as error:
        raise ExternalIPProviderError(str(error)) from error


def _ipv4(value: Any, context: str) -> str:
    return str(
        network.validate_ipv4_address(
            value,
            context,
            reject_unspecified=True,
            error_type=ExternalIPProviderError,
        )
    )


def _interface(value: Any, context: str) -> str:
    if not isinstance(value, str) or SAFE_INTERFACE_NAME.fullmatch(value) is None:
        raise ExternalIPProviderError(f"{context} is invalid")
    return value


def _owner(uid: str) -> str:
    if not isinstance(uid, str) or OWNER_COMMENT.fullmatch(f"osac-eia:{uid}:in") is None:
        raise ExternalIPProviderError("ExternalIPAttachment UID is invalid")
    return f"osac-eia:{uid}"


def _ensure_iptables_rule(table: str, chain: str, rule: list[str], *, insert: bool) -> bool:
    return network.ensure_iptables_rule(
        _run,
        table,
        chain,
        rule,
        insert=insert,
        error_type=ExternalIPProviderError,
    )


def _delete_iptables_rule(
    table: str,
    chain: str,
    rule: list[str],
    *,
    namespace: str | None = None,
) -> bool:
    return network.delete_iptables_rule(
        _run,
        table,
        chain,
        rule,
        namespace=namespace,
        error_message="too many duplicate owned iptables rules",
        error_type=ExternalIPProviderError,
    )


def _chain_rules() -> list[list[str]]:
    return network.iptables_chain_rules(_run, "filter", EXTERNAL_FORWARD_CHAIN)


def _forwarding_rule_signature(rule: list[str]) -> tuple[list[tuple[str, str]], list[str]]:
    """Compare selector semantics without relying on iptables output ordering."""
    selectors: list[tuple[str, str]] = []
    remainder: list[str] = []
    index = 0
    while index < len(rule):
        token = rule[index]
        if token in {"-d", "-i", "-o", "-s"}:
            if index + 1 >= len(rule):
                raise ExternalIPProviderError("ExternalIP forwarding rule has an incomplete selector")
            selectors.append((token, rule[index + 1]))
            index += 2
        elif token == "--ctstate":
            if index + 1 >= len(rule):
                raise ExternalIPProviderError("ExternalIP forwarding rule has incomplete conntrack state")
            states = rule[index + 1].split(",")
            remainder.extend((token, ",".join(sorted(states))))
            index += 2
        else:
            remainder.append(token)
            index += 1
    return sorted(selectors), remainder


def verify_external_forwarding_chain() -> None:
    """Reject broad rules in the shared chain used before VN host isolation drops."""
    rules = _chain_rules()
    if not rules:
        return
    returns = [index for index, rule in enumerate(rules) if rule == ["-j", "RETURN"]]
    if len(returns) != 1 or returns[0] != len(rules) - 1:
        raise ExternalIPProviderError("ExternalIP forwarding chain must end with one RETURN")
    for rule in rules[:-1]:
        if not rule or rule[-1] != "ACCEPT" or "-j" not in rule:
            raise ExternalIPProviderError("ExternalIP forwarding chain has an unsupported rule")
        try:
            comment_index = rule.index("--comment")
            comment = rule[comment_index + 1]
        except (ValueError, IndexError) as error:
            raise ExternalIPProviderError("ExternalIP forwarding rule has no owner comment") from error
        match = OWNER_COMMENT.fullmatch(comment)
        if match is None:
            raise ExternalIPProviderError("ExternalIP forwarding rule owner is invalid")
        if "-i" not in rule or "-o" not in rule:
            raise ExternalIPProviderError("ExternalIP forwarding rule interfaces are missing")
        external_ip = None
        for option in ("-d", "-s"):
            if option in rule:
                index = rule.index(option)
                if index + 1 < len(rule) and rule[index + 1].endswith("/32"):
                    external_ip = rule[index + 1][:-3]
                    _ipv4(external_ip, "ExternalIP forwarding address")
        if external_ip is None:
            raise ExternalIPProviderError("ExternalIP forwarding rule is not address-scoped")
        if match.group(2) == "in":
            expected = [
                "-i", _interface(rule[rule.index("-i") + 1], "ExternalIP uplink"),
                "-o", _interface(rule[rule.index("-o") + 1], "VirtualNetwork interface"),
                "-d", f"{external_ip}/32", "-m", "comment", "--comment", comment,
                "-j", "ACCEPT",
            ]
        else:
            expected = [
                "-i", _interface(rule[rule.index("-i") + 1], "VirtualNetwork interface"),
                "-o", _interface(rule[rule.index("-o") + 1], "ExternalIP uplink"),
                "-s", f"{external_ip}/32", "-m", "conntrack", "--ctstate",
                "ESTABLISHED,RELATED", "-m", "comment", "--comment", comment,
                "-j", "ACCEPT",
            ]
        if _forwarding_rule_signature(rule) != _forwarding_rule_signature(expected):
            raise ExternalIPProviderError("ExternalIP forwarding rule is broader than its contract")


def _ensure_external_forwarding_chain() -> bool:
    changed = False
    chain = _run(["iptables", "-w", "-t", "filter", "-S", EXTERNAL_FORWARD_CHAIN], check=False)
    if chain.returncode != 0:
        _run(["iptables", "-w", "-t", "filter", "-N", EXTERNAL_FORWARD_CHAIN])
        changed = True

    forward = _run(["iptables", "-w", "-t", "filter", "-S", "FORWARD"]).stdout.splitlines()
    hook = f"-A FORWARD -j {EXTERNAL_FORWARD_CHAIN}"
    if forward.count(hook) > 1:
        raise ExternalIPProviderError("duplicate ExternalIP forwarding hooks exist")
    if hook not in forward:
        _run(["iptables", "-w", "-t", "filter", "-I", "FORWARD", "1", "-j", EXTERNAL_FORWARD_CHAIN])
        changed = True
    elif forward[0] != hook:
        _run(["iptables", "-w", "-t", "filter", "-D", "FORWARD", "-j", EXTERNAL_FORWARD_CHAIN])
        _run(["iptables", "-w", "-t", "filter", "-I", "FORWARD", "1", "-j", EXTERNAL_FORWARD_CHAIN])
        changed = True

    rules = _chain_rules()
    if ["-j", "RETURN"] not in rules:
        _run(["iptables", "-w", "-t", "filter", "-A", EXTERNAL_FORWARD_CHAIN, "-j", "RETURN"])
        changed = True
    verify_external_forwarding_chain()
    return changed


def _forwarding_rules(attachment: dict[str, Any]) -> tuple[list[str], list[str]]:
    provider = attachment["provider"]
    address = f"{attachment['context']['external_ip']['address']}/32"
    owner = _owner(attachment["uid"])
    inbound = [
        "-i", provider["external_interface"], "-o", provider["host_interface"],
        "-d", address, "-m", "comment", "--comment", f"{owner}:in", "-j", "ACCEPT",
    ]
    outbound = [
        "-i", provider["host_interface"], "-o", provider["external_interface"],
        "-s", address, "-m", "conntrack", "--ctstate", "ESTABLISHED,RELATED",
        "-m", "comment", "--comment", f"{owner}:out", "-j", "ACCEPT",
    ]
    return inbound, outbound


def _validate_parent(parent: dict[str, Any], subnet: dict[str, Any], attachment: dict[str, Any]) -> None:
    provider = attachment["provider"]
    if not network.namespace_exists(parent["namespace_name"]):
        raise ExternalIPProviderError("VirtualNetwork namespace is not present")
    host_link = network.link_details(None, provider["host_interface"])
    namespace_link = network.link_details(parent["namespace_name"], provider["namespace_interface"])
    if host_link is None or namespace_link is None:
        raise ExternalIPProviderError("VirtualNetwork transit interfaces are not present")
    if host_link.get("ifalias") != f"osac-vn:{parent['uid']}" or host_link.get("linkinfo", {}).get("info_kind") != "veth":
        raise ExternalIPProviderError("VirtualNetwork host interface ownership is invalid")
    subnet_link = network.link_details(parent["namespace_name"], subnet["vlan_interface"])
    if subnet_link is None or "UP" not in subnet_link.get("flags", []):
        raise ExternalIPProviderError("Subnet VLAN interface is not ready")
    uplink = network.link_details(None, provider["external_interface"])
    if uplink is None or "UP" not in uplink.get("flags", []):
        raise ExternalIPProviderError("ExternalIP provider uplink is not ready")
    if subnet["virtual_network_uid"] != parent["uid"] or subnet["phase"] != "ready":
        raise ExternalIPProviderError("Subnet is not Ready under the saved VirtualNetwork")


def _external_route_lines(address: str) -> list[list[str]]:
    prefix = f"{_ipv4(address, 'ExternalIP address')}/32"
    pattern = f"^ip route {re.escape(prefix)}[[:space:]]"
    output = _run(["vtysh", "-c", f"show running-config | include {pattern}"]).stdout
    return [
        shlex.split(line.strip())
        for line in output.splitlines()
        if line.strip()
    ]


def _route_output(address: str):
    prefix = f"{_ipv4(address, 'ExternalIP address')}/32"
    return _run(["vtysh", "-c", f"show ip route {prefix}"], check=False)


def _route_uses_next_hop(address: str, next_hop: str) -> bool:
    result = _route_output(address)
    if result.returncode != 0:
        return False
    lines = result.stdout.splitlines()
    exact_route = any(f"{address}/32" in line for line in lines)
    return exact_route and any(next_hop in line for line in lines)


def _configured_external_route(
    address: str, next_hop: str, *, mismatch_message: str
) -> tuple[str, bool]:
    prefix = f"{address}/32"
    configured = _external_route_lines(address)
    if any(len(line) < 4 or line[:3] != ["ip", "route", prefix] for line in configured):
        raise ExternalIPProviderError("ExternalIP route configuration is malformed")
    if any(line[3] != next_hop for line in configured):
        raise ExternalIPProviderError(mismatch_message)
    return prefix, bool(configured)


def ensure_external_route(address: str, next_hop: str) -> bool:
    address = _ipv4(address, "ExternalIP address")
    next_hop = _ipv4(next_hop.split("/", 1)[0], "VirtualNetwork transit next hop")
    prefix, configured = _configured_external_route(
        address,
        next_hop,
        mismatch_message="ExternalIP route is configured with a different next hop",
    )
    changed = False
    if not configured:
        _run(["vtysh", "-c", "configure terminal", "-c", f"ip route {prefix} {next_hop}", "-c", "end"])
        changed = True
    if not _route_uses_next_hop(address, next_hop):
        raise ExternalIPProviderError("ExternalIP /32 route did not converge through its saved next hop")
    return changed


def withdraw_external_route(address: str, next_hop: str) -> bool:
    address = _ipv4(address, "ExternalIP address")
    next_hop = _ipv4(next_hop.split("/", 1)[0], "VirtualNetwork transit next hop")
    prefix, configured = _configured_external_route(
        address,
        next_hop,
        mismatch_message="ExternalIP route changed next hop; refusing to remove it",
    )
    changed = configured
    if configured:
        _run(["vtysh", "-c", "configure terminal", "-c", f"no ip route {prefix} {next_hop}", "-c", "end"])
    if _route_uses_next_hop(address, next_hop):
        raise ExternalIPProviderError("ExternalIP /32 route remains after withdrawal")
    result = _route_output(address)
    if result.returncode == 0 and f"{address}/32" in result.stdout:
        raise ExternalIPProviderError("an ExternalIP /32 route remains after withdrawal")
    return changed


def _conntrack_matches(namespace: str, address: str) -> list[str]:
    needle = {f"src={address}", f"dst={address}"}
    matches: list[str] = []
    for selector in ("-s", "-d"):
        result = _run(
            [
                "ip", "netns", "exec", namespace, "conntrack", "-L", "-f", "ipv4",
                selector, address,
            ],
            check=False,
        )
        if result.returncode != 0:
            raise ExternalIPProviderError("could not inspect VirtualNetwork conntrack state")
        matches.extend(
            line for line in result.stdout.splitlines() if needle.intersection(line.split())
        )
    return matches


def _delete_external_conntrack(namespace: str, address: str) -> bool:
    changed = False
    matches = _conntrack_matches(namespace, address)
    if matches:
        _run(["ip", "netns", "exec", namespace, "conntrack", "-D", "-f", "ipv4", "-s", address], check=False)
        _run(["ip", "netns", "exec", namespace, "conntrack", "-D", "-f", "ipv4", "-d", address], check=False)
        changed = True
    if _conntrack_matches(namespace, address):
        raise ExternalIPProviderError("ExternalIP conntrack state remains after cleanup")
    return changed


def _cleanup_empty_external_chain() -> bool:
    rules = _chain_rules()
    if not rules:
        return False
    verify_external_forwarding_chain()
    if rules != [["-j", "RETURN"]]:
        return False
    hook = ["iptables", "-w", "-t", "filter", "-C", "FORWARD", "-j", EXTERNAL_FORWARD_CHAIN]
    if _run(hook, check=False).returncode == 0:
        _run(["iptables", "-w", "-t", "filter", "-D", "FORWARD", "-j", EXTERNAL_FORWARD_CHAIN])
    _run(["iptables", "-w", "-t", "filter", "-F", EXTERNAL_FORWARD_CHAIN])
    _run(["iptables", "-w", "-t", "filter", "-X", EXTERNAL_FORWARD_CHAIN])
    return True


def reconcile_external_ip_attachment(
    parent: dict[str, Any], subnet: dict[str, Any], attachment: dict[str, Any]
) -> bool:
    _validate_parent(parent, subnet, attachment)
    context = attachment["context"]
    namespace = parent["namespace_name"]
    external_ip = _ipv4(context["external_ip"]["address"], "ExternalIP address")
    target_ip = _ipv4(context["destination"]["address"], "ExternalIP destination address")
    provider = attachment["provider"]
    _interface(provider["namespace_interface"], "VirtualNetwork namespace interface")
    _interface(provider["host_interface"], "VirtualNetwork host interface")
    _interface(provider["external_interface"], "ExternalIP uplink")
    owner = _owner(attachment["uid"])

    nat_rule = [
        "-d", f"{external_ip}/32", "-m", "comment", "--comment", f"{owner}:dnat",
        "-j", "DNAT", "--to-destination", target_ip,
    ]
    changed = False
    prefix = ["ip", "netns", "exec", namespace, "iptables", "-w", "-t", "nat"]
    if _run([*prefix, "-C", "PREROUTING", *nat_rule], check=False).returncode != 0:
        _run([*prefix, "-A", "PREROUTING", *nat_rule])
        changed = True
    if _run([*prefix, "-C", "PREROUTING", *nat_rule], check=False).returncode != 0:
        raise ExternalIPProviderError("ExternalIP DNAT rule did not converge")

    changed = _ensure_external_forwarding_chain() or changed
    inbound, outbound = _forwarding_rules(attachment)
    changed = _ensure_iptables_rule("filter", EXTERNAL_FORWARD_CHAIN, inbound, insert=True) or changed
    changed = _ensure_iptables_rule("filter", EXTERNAL_FORWARD_CHAIN, outbound, insert=True) or changed
    verify_external_forwarding_chain()

    forwarding = _run(["sysctl", "-n", "net.ipv4.ip_forward"]).stdout.strip()
    if forwarding != "1":
        _run(["sysctl", "-w", "net.ipv4.ip_forward=1"])
        changed = True

    changed = ensure_external_route(external_ip, provider["next_hop"]) or changed
    if _run([*prefix, "-C", "PREROUTING", *nat_rule], check=False).returncode != 0:
        raise ExternalIPProviderError("ExternalIP DNAT rule is absent after route installation")
    if not _route_uses_next_hop(external_ip, provider["next_hop"].split("/", 1)[0]):
        raise ExternalIPProviderError("ExternalIP route is absent after installation")
    return changed


def delete_external_ip_attachment(attachment: dict[str, Any]) -> bool:
    context = attachment["context"]
    provider = attachment["provider"]
    external_ip = _ipv4(context["external_ip"]["address"], "ExternalIP address")
    namespace = provider["namespace_name"]
    owner = _owner(attachment["uid"])
    changed = withdraw_external_route(external_ip, provider["next_hop"])

    prefix = ["ip", "netns", "exec", namespace, "iptables", "-w", "-t", "nat"]
    nat_rule = [
        "-d", f"{external_ip}/32", "-m", "comment", "--comment", f"{owner}:dnat",
        "-j", "DNAT", "--to-destination", context["destination"]["address"],
    ]
    if network.namespace_exists(namespace):
        changed = _delete_iptables_rule(
            "nat", "PREROUTING", nat_rule, namespace=namespace
        ) or changed

    inbound, outbound = _forwarding_rules(attachment)
    changed = _delete_iptables_rule("filter", EXTERNAL_FORWARD_CHAIN, inbound) or changed
    changed = _delete_iptables_rule("filter", EXTERNAL_FORWARD_CHAIN, outbound) or changed
    if network.namespace_exists(namespace):
        changed = _delete_external_conntrack(namespace, external_ip) or changed
    changed = _cleanup_empty_external_chain() or changed
    return changed


MANAGEMENT_FORWARD_CHAIN = "OSAC-MGMT-EXTERNAL"
MANAGEMENT_ROUTE_TAG = 4242
MANAGEMENT_PROVIDER_KEYS = {"host_name", "host_interface", "external_interface"}
MANAGEMENT_ROUTING_DOMAIN_KEYS = {"type"}
SAFE_HOST_NAME = re.compile(r"^[A-Za-z0-9_.-]{1,253}$")


def _management_record(attachment: dict[str, Any]) -> dict[str, str]:
    """Validate the resolved management attachment path used by the helpers."""
    if not isinstance(attachment, dict):
        raise ExternalIPProviderError("management attachment state is invalid")
    owner = _owner(attachment.get("uid"))
    context = attachment.get("context")
    if not isinstance(context, dict):
        raise ExternalIPProviderError("management attachment context is invalid")
    external = context.get("external_ip")
    destination = context.get("destination")
    if not isinstance(external, dict) or not isinstance(destination, dict):
        raise ExternalIPProviderError("management attachment destination is invalid")
    external_ip = _ipv4(external.get("address"), "ExternalIP address")
    vip = _ipv4(destination.get("address"), "management destination address")
    domain = destination.get("routing_domain")
    if (
        not isinstance(domain, dict)
        or set(domain) != MANAGEMENT_ROUTING_DOMAIN_KEYS
        or domain.get("type") != "provider_management"
    ):
        raise ExternalIPProviderError("management attachment routing domain is invalid")
    provider = attachment.get("provider")
    if not isinstance(provider, dict) or set(provider) != MANAGEMENT_PROVIDER_KEYS:
        raise ExternalIPProviderError("management attachment provider state is invalid")
    host_name = provider.get("host_name")
    if not isinstance(host_name, str) or SAFE_HOST_NAME.fullmatch(host_name) is None:
        raise ExternalIPProviderError("management attachment host name is invalid")
    return {
        "uid": attachment["uid"],
        "owner": owner,
        "external_ip": external_ip,
        "vip": vip,
        "host_interface": _interface(provider.get("host_interface"), "management host interface"),
        "external_interface": _interface(
            provider.get("external_interface"), "management external interface"
        ),
    }


def _management_preflight(record: dict[str, str]) -> None:
    """Require forwarding and ready host links; never change forwarding policy."""
    for interface, context in (
        (record["host_interface"], "management host interface"),
        (record["external_interface"], "management external interface"),
    ):
        link = network.link_details(None, interface)
        if link is None or "UP" not in link.get("flags", []):
            raise ExternalIPProviderError(f"{context} is not ready")
    forwarding = _run(["sysctl", "-n", "net.ipv4.ip_forward"]).stdout.strip()
    if forwarding != "1":
        raise ExternalIPProviderError(
            "host IPv4 forwarding must be enabled before management attachment"
        )


def _management_route_prefix(address: str) -> str:
    return f"{_ipv4(address, 'ExternalIP address')}/32"


def _management_route_lines(address: str) -> list[list[str]]:
    prefix = _management_route_prefix(address)
    pattern = f"^ip route {re.escape(prefix)}[[:space:]]"
    output = _run(["vtysh", "-c", f"show running-config | include {pattern}"]).stdout
    return [shlex.split(line.strip()) for line in output.splitlines() if line.strip()]


def _management_route_is_owned(line: list[str], prefix: str) -> bool:
    if len(line) < 3 or line[:3] != ["ip", "route", prefix]:
        return False
    if len(line) < 4 or line[3].lower() not in {"null0", "blackhole", "reject"}:
        return False
    if "tag" not in line:
        return False
    tag_index = line.index("tag") + 1
    return tag_index < len(line) and line[tag_index] == str(MANAGEMENT_ROUTE_TAG)


def _management_route_configured(address: str) -> bool:
    prefix = _management_route_prefix(address)
    configured = _management_route_lines(address)
    foreign = [line for line in configured if not _management_route_is_owned(line, prefix)]
    if foreign:
        raise ExternalIPProviderError(
            "ExternalIP /32 route is not owned by OSAC management attachments"
        )
    return bool(configured)


def _management_route_present(address: str) -> bool:
    prefix = _management_route_prefix(address)
    result = _run(["vtysh", "-c", f"show ip route {prefix}"], check=False)
    return (
        result.returncode == 0
        and prefix in result.stdout
        and "null0" in result.stdout.lower()
    )


def _ensure_management_route(address: str) -> bool:
    prefix = _management_route_prefix(address)
    changed = False
    if not _management_route_configured(address):
        _run(
            [
                "vtysh",
                "-c",
                "configure terminal",
                "-c",
                f"ip route {prefix} Null0 tag {MANAGEMENT_ROUTE_TAG}",
                "-c",
                "end",
            ]
        )
        changed = True
    if not _management_route_present(address):
        raise ExternalIPProviderError("ExternalIP /32 route did not converge")
    return changed


def _withdraw_management_route(address: str) -> bool:
    prefix = _management_route_prefix(address)
    changed = False
    if _management_route_configured(address):
        _run(
            [
                "vtysh",
                "-c",
                "configure terminal",
                "-c",
                f"no ip route {prefix} Null0",
                "-c",
                "end",
            ]
        )
        changed = True
    if _management_route_lines(address):
        raise ExternalIPProviderError("ExternalIP /32 route remains after withdrawal")
    if _management_route_present(address):
        raise ExternalIPProviderError("an ExternalIP /32 route remains after withdrawal")
    return changed


def _management_chain_rules() -> list[list[str]]:
    return network.iptables_chain_rules(_run, "filter", MANAGEMENT_FORWARD_CHAIN)


def _verify_management_forward_chain() -> None:
    rules = _management_chain_rules()
    if not rules:
        raise ExternalIPProviderError("management forwarding chain has no rules")
    if rules[-1] != ["-j", "RETURN"] or rules.count(["-j", "RETURN"]) != 1:
        raise ExternalIPProviderError(
            "management forwarding chain must end with one RETURN"
        )
    for rule in rules[:-1]:
        if not rule or rule[-1] != "ACCEPT" or "-j" not in rule:
            raise ExternalIPProviderError("management forwarding chain has an unsupported rule")
        try:
            comment = rule[rule.index("--comment") + 1]
        except (ValueError, IndexError) as error:
            raise ExternalIPProviderError(
                "management forwarding rule has no owner comment"
            ) from error
        match = OWNER_COMMENT.fullmatch(comment)
        if match is None:
            raise ExternalIPProviderError("management forwarding rule owner is invalid")
        if "--ctorigdst" not in rule or "-m" not in rule:
            raise ExternalIPProviderError(
                "management forwarding rule is not connection scoped"
            )
        origin_index = rule.index("--ctorigdst") + 1
        if origin_index >= len(rule) or not rule[origin_index].endswith("/32"):
            raise ExternalIPProviderError(
                "management forwarding rule has an invalid original destination"
            )
        address_option = "-d" if match.group(2) == "in" else "-s"
        if address_option not in rule:
            raise ExternalIPProviderError(
                "management forwarding rule is not address scoped"
            )
        address_index = rule.index(address_option) + 1
        if address_index >= len(rule) or not rule[address_index].endswith("/32"):
            raise ExternalIPProviderError(
                "management forwarding rule has an invalid address"
            )
        if match.group(2) == "in":
            if "-i" not in rule or "DNAT" not in rule:
                raise ExternalIPProviderError(
                    "management inbound forwarding rule is not interface scoped"
                )
        elif "ESTABLISHED,RELATED" not in rule:
            raise ExternalIPProviderError(
                "management reply forwarding rule is not connection scoped"
            )


def _ensure_management_forward_chain() -> bool:
    changed = False
    exists = _run(
        ["iptables", "-w", "-t", "filter", "-S", MANAGEMENT_FORWARD_CHAIN],
        check=False,
    )
    if exists.returncode != 0:
        _run(
            ["iptables", "-w", "-t", "filter", "-N", MANAGEMENT_FORWARD_CHAIN]
        )
        changed = True
    forward = _run(["iptables", "-w", "-t", "filter", "-S", "FORWARD"]).stdout.splitlines()
    hook = f"-A FORWARD -j {MANAGEMENT_FORWARD_CHAIN}"
    if forward.count(hook) > 1:
        raise ExternalIPProviderError("duplicate management forwarding hooks exist")
    if hook not in forward:
        _run(
            ["iptables", "-w", "-t", "filter", "-I", "FORWARD", "2", "-j",
             MANAGEMENT_FORWARD_CHAIN]
        )
        changed = True
    rules = _management_chain_rules()
    if ["-j", "RETURN"] not in rules:
        _run(
            ["iptables", "-w", "-t", "filter", "-A", MANAGEMENT_FORWARD_CHAIN,
             "-j", "RETURN"]
        )
        changed = True
    _verify_management_forward_chain()
    return changed


def _management_nat_rule(record: dict[str, str]) -> list[str]:
    return [
        "-d", f"{record['external_ip']}/32",
        "-m", "comment", "--comment", f"{record['owner']}:dnat",
        "-j", "DNAT", "--to-destination", record["vip"],
    ]


def _management_forward_rules(record: dict[str, str]) -> tuple[list[str], list[str]]:
    external = f"{record['external_ip']}/32"
    vip = f"{record['vip']}/32"
    owner = record["owner"]
    inbound = [
        "-i", record["external_interface"],
        "-d", vip,
        "-m", "conntrack", "--ctstate", "DNAT", "--ctorigdst", external,
        "-m", "comment", "--comment", f"{owner}:in",
        "-j", "ACCEPT",
    ]
    outbound = [
        "-s", vip,
        "-m", "conntrack", "--ctstate", "ESTABLISHED,RELATED", "--ctorigdst", external,
        "-m", "comment", "--comment", f"{owner}:out",
        "-j", "ACCEPT",
    ]
    return inbound, outbound


def _management_conntrack_matches(address: str) -> list[str]:
    needle = {f"src={address}", f"dst={address}"}
    matches: list[str] = []
    for selector in ("-s", "-d"):
        result = _run(
            ["conntrack", "-L", "-f", "ipv4", selector, address],
            check=False,
        )
        if result.returncode != 0:
            raise ExternalIPProviderError(
                "could not inspect management connection state"
            )
        matches.extend(
            line for line in result.stdout.splitlines() if needle.intersection(line.split())
        )
    return matches


def _delete_management_conntrack(address: str) -> bool:
    changed = False
    if _management_conntrack_matches(address):
        _run(["conntrack", "-D", "-f", "ipv4", "-d", address], check=False)
        _run(["conntrack", "-D", "-f", "ipv4", "-s", address], check=False)
        changed = True
    if _management_conntrack_matches(address):
        raise ExternalIPProviderError(
            "management connection state remains after cleanup"
        )
    return changed


def _cleanup_management_chain() -> bool:
    rules = _management_chain_rules()
    if not rules:
        return False
    if rules != [["-j", "RETURN"]]:
        return False
    hook = [
        "iptables", "-w", "-t", "filter", "-C", "FORWARD",
        "-j", MANAGEMENT_FORWARD_CHAIN,
    ]
    if _run(hook, check=False).returncode == 0:
        _run(
            ["iptables", "-w", "-t", "filter", "-D", "FORWARD",
             "-j", MANAGEMENT_FORWARD_CHAIN]
        )
    _run(["iptables", "-w", "-t", "filter", "-F", MANAGEMENT_FORWARD_CHAIN])
    _run(["iptables", "-w", "-t", "filter", "-X", MANAGEMENT_FORWARD_CHAIN])
    return True


def reconcile_management_external_ip_attachment(attachment: dict[str, Any]) -> bool:
    """Install host DNAT for a provider management destination and publish its /32."""
    record = _management_record(attachment)
    _management_preflight(record)
    route_configured = _management_route_configured(record["external_ip"])
    changed = _ensure_iptables_rule(
        "nat", "PREROUTING", _management_nat_rule(record), insert=False
    )
    changed = _ensure_management_forward_chain() or changed
    inbound, outbound = _management_forward_rules(record)
    changed = _ensure_iptables_rule(
        "filter", MANAGEMENT_FORWARD_CHAIN, inbound, insert=True
    ) or changed
    changed = _ensure_iptables_rule(
        "filter", MANAGEMENT_FORWARD_CHAIN, outbound, insert=True
    ) or changed
    _verify_management_forward_chain()
    if not route_configured:
        changed = _ensure_management_route(record["external_ip"]) or changed
    elif not _management_route_present(record["external_ip"]):
        raise ExternalIPProviderError("ExternalIP /32 route did not converge")
    if _run(
        ["iptables", "-w", "-t", "nat", "-C", "PREROUTING", *_management_nat_rule(record)],
        check=False,
    ).returncode != 0:
        raise ExternalIPProviderError(
            "management DNAT rule is absent after route installation"
        )
    return changed


def delete_management_external_ip_attachment(attachment: dict[str, Any]) -> bool:
    """Withdraw the owned route, then remove only this attachment's host state."""
    record = _management_record(attachment)
    changed = _withdraw_management_route(record["external_ip"])
    changed = _delete_iptables_rule(
        "nat", "PREROUTING", _management_nat_rule(record)
    ) or changed
    inbound, outbound = _management_forward_rules(record)
    changed = _delete_iptables_rule(
        "filter", MANAGEMENT_FORWARD_CHAIN, inbound
    ) or changed
    changed = _delete_iptables_rule(
        "filter", MANAGEMENT_FORWARD_CHAIN, outbound
    ) or changed
    changed = _delete_management_conntrack(record["external_ip"]) or changed
    changed = _cleanup_management_chain() or changed
    return changed
