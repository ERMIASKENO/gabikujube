"""Offline gate for `terraform show -json` on the operator's saved dev plan."""

import json
import re
import sys

from verify_dev_retirement import NODES, PLATFORM, SHARED, UUID, Unverified, dev_subscription


# Only unambiguous AzureRM management-plane IDs. Do not infer a type from
# an address prefix, tag, display name, parent module or a provider namespace.
KINDS = {
    "azurerm_resource_group": "",
    "azurerm_virtual_network": "microsoft.network/virtualnetworks",
    "azurerm_network_security_group": "microsoft.network/networksecuritygroups",
    "azurerm_public_ip": "microsoft.network/publicipaddresses",
    "azurerm_nat_gateway": "microsoft.network/natgateways",
    "azurerm_private_dns_zone": "microsoft.network/privatednszones",
    "azurerm_container_registry": "microsoft.containerregistry/registries",
    "azurerm_log_analytics_workspace": "microsoft.operationalinsights/workspaces",
    "azurerm_monitor_action_group": "microsoft.insights/actiongroups",
    "azurerm_monitor_metric_alert": "microsoft.insights/metricalerts",
    "azurerm_user_assigned_identity": "microsoft.managedidentity/userassignedidentities",
}
PROVIDER = "registry.terraform.io/hashicorp/azurerm"
DENY = (SHARED, "stshopspheretf056836ea", "platform/dev.tfstate")
CLIENT = "data.azurerm_client_config.current"
SCOPE_FIELDS = {"scope", "scopes", "parent_id", "managed_by"}


class Hold(ValueError):
    pass


def require(ok, reason):
    if not ok:
        raise Hold(reason)


def pairs(items):
    result = dict(items)
    require(len(result) == len(items), "duplicate JSON key")
    return result


def arm(value, pin):
    require(isinstance(value, str) and value.isascii(), "missing or opaque ARM ID")
    parts = value.lower().split("/")
    require(len(parts) in (5, 9) and parts[:4] == ["", "subscriptions", pin, "resourcegroups"]
            and parts[4] in (PLATFORM, NODES), "unproved subscription or group")
    if len(parts) == 5:
        return parts[4], "", parts[4]
    kind = "/".join(parts[6:8])
    require(parts[5] == "providers" and kind in KINDS.values()
            and re.fullmatch(r"[a-z0-9_-][a-z0-9_.-]*", parts[8]), "unreviewed ARM ID shape")
    return parts[4], kind, parts[8]


def inspect(value, pin, field=""):
    if value is not None and field in {"resource_group_name", "node_resource_group", "subscription_id",
                                       "id", "scope", "parent_id", "managed_by"}:
        require(isinstance(value, str) and value, "malformed scope field")
    if value is not None and (field.endswith(("_id", "_ids")) or field == "scopes"):
        require(isinstance(value, str) or isinstance(value, list) and
                all(isinstance(item, str) and item for item in value), "malformed ID field")
    if isinstance(value, dict):
        for key, child in value.items():
            inspect(key, pin)
            inspect(child, pin, key.lower())
    elif isinstance(value, list):
        for child in value:
            inspect(child, pin, field)
    elif value is not None and value != "":
        text = value.lower() if isinstance(value, str) else ""
        require(not any(s in text for s in DENY) and text != "tfstate", "retained backend reference")
        if field in {"resource_group_name", "node_resource_group"}:
            require(text in (PLATFORM, NODES), "unproved group name")
        if field == "subscription_id":
            require(text == pin, "unproved subscription")
        elif (field.endswith(("_id", "_ids")) or field in SCOPE_FIELDS or field == "id"
              or any(s in text for s in ("/subscriptions", "/resourcegroups", "/providers", "%2f", "%25", "\\"))):
            arm(value, pin)


def identity(row, values, pin):
    require(row["provider_name"] == PROVIDER and isinstance(values, dict), "unreviewed provider or values")
    if row["mode"] == "data":
        # A local provider identity read, not a removable Azure object.
        require(row["address"] == CLIENT and row["type"] == "azurerm_client_config"
                and row["name"] == "current" and values["subscription_id"].lower() == pin
                and set(values) <= {"id", "subscription_id", "tenant_id", "client_id", "object_id"}
                and all(re.fullmatch(UUID, values[k]) for k in ("tenant_id", "client_id", "object_id")),
                "unreviewed data source")
        # AzureRM's computed opaque data-source ID is not a resource scope.
        require(isinstance(values["id"], str) and values["id"] and
                re.fullmatch(r"[A-Za-z0-9+=_-]+", values["id"]), "unreviewed identity-read ID")
        return
    require(row["mode"] == "managed" and row["type"] in KINDS, "unreviewed managed resource type")
    inspect(values, pin)
    group, kind, name = arm(values["id"], pin)
    require(group == PLATFORM and kind == KINDS[row["type"]] and name == values["name"].lower()
            and (not kind or values["resource_group_name"].lower() == group), "inconsistent resource identity")
    if not kind:
        require(row["address"] == "azurerm_resource_group.this", "unreviewed resource group")


def inventory(module, pin):
    result = {}

    def visit(node):
        require(isinstance(node, dict) and not set(node) - {"address", "resources", "child_modules"}
                and all(isinstance(node.get(k, []), list) for k in ("resources", "child_modules")),
                "unsupported inventory shape")
        for row in node.get("resources", []):
            identity(row, row["values"], pin)
            addr = row["address"]
            require(addr not in result, "duplicate inventory address")
            result[addr] = row
        for child in node.get("child_modules", []):
            visit(child)

    visit(module)
    return result


def known(mask):
    if isinstance(mask, dict):
        return all(known(x) for x in mask.values())
    if isinstance(mask, list):
        return all(known(x) for x in mask)
    return mask is False


def validate(p, pin):
    require(p["format_version"] == "1.2" and p["terraform_version"] == "1.17.2"
            and p["complete"] is True and p["applyable"] is True and p["errored"] is False,
            "wrong version, partial, inapplicable or errored plan")
    require(not set(p) - set("format_version terraform_version variables planned_values resource_changes "
            "resource_drift output_changes prior_state configuration relevant_attributes checks timestamp "
            "applyable complete errored deferred_changes action_invocations".split())
            and all(p.get(k, []) == [] for k in ("resource_drift", "deferred_changes", "action_invocations")),
            "unreviewed, deferred or drifted plan")
    require(isinstance(p["resource_changes"], list) and isinstance(p["planned_values"], dict)
            and "root_module" in p["planned_values"] and isinstance(p.get("checks", []), list),
            "missing or unsupported inventory")
    require(all(c["status"] == "pass" and all(i["status"] == "pass" for i in c.get("instances", []))
                for c in p.get("checks", [])), "unresolved Terraform check")
    inputs = {k: v["value"] for k, v in p["variables"].items()}
    require(inputs["env"] == "dev" and inputs["project"] == "shopsphere" and inputs["location"] == "westeurope"
            and inputs["subscription_id"].lower() == pin and inputs["register_resource_providers"] is False
            and inputs["unique_suffix"] == "", "wrong scope inputs")
    prior = inventory(p["prior_state"]["values"]["root_module"], pin)
    final = inventory(p["planned_values"]["root_module"], pin)
    require(not any(r["mode"] == "managed" for r in final.values()), "managed resources would remain")
    managed = {a for a, r in prior.items() if r["mode"] == "managed"}
    require("azurerm_resource_group.this" in managed, "missing platform group in prior state")
    seen, removed = set(), set()
    for row in p["resource_changes"]:
        addr, change = row["address"], row["change"]
        require(addr not in seen and not {"deposed", "previous_address"} & row.keys()
                and not {"importing", "generated_config"} & change.keys()
                and known(change.get("after_unknown", False)), "duplicate, moved, imported or unknown change")
        seen.add(addr)
        if row["mode"] == "data" and change["actions"] in (["no-op"], ["read"]):
            identity(row, change["after"], pin)
            if change.get("before") is not None:
                identity(row, change["before"], pin)
            continue
        require(row["mode"] == "managed" and change["actions"] == ["delete"] and change["after"] is None,
                "not a simple managed deletion")
        identity(row, change["before"], pin)
        require(addr in managed and prior[addr]["type"] == row["type"]
                and prior[addr]["values"] == change["before"], "prior inventory mismatch")
        removed.add(addr)
    require(removed == managed, "incomplete deletion coverage")
    for change in p.get("output_changes", {}).values():
        require(change["actions"] in (["delete"], ["no-op"]) and change.get("after") is None
                and known(change.get("after_unknown", False)), "unreviewed output change")
        inspect(change.get("before"), pin)
    return len(removed)


def main():
    try:
        require(len(sys.argv) == 1, "read plan JSON from standard input only")
        doc = json.load(sys.stdin, object_pairs_hook=pairs, parse_constant=lambda _: require(False, "invalid number"))
        count = validate(doc, dev_subscription())
    except Hold as exc:
        print(f"HOLD: {exc}", file=sys.stderr)
        return 2
    except (ValueError, KeyError, TypeError, AttributeError, OSError, RecursionError, Unverified):
        print("HOLD: unreadable or unsupported plan or dev pin", file=sys.stderr)
        return 2
    print(f"Scope gate passed for {count} managed deletions; private human review still required.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
