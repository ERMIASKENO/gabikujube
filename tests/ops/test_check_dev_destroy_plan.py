import copy
import io
import json
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts/ops"))
import check_dev_destroy_plan as gate

PIN = "11111111-2222-3333-4444-555555555555"
GROUP = f"/subscriptions/{PIN}/resourceGroups/{gate.PLATFORM}"


def plan():
    group = dict(mode="managed", type="azurerm_resource_group", address="azurerm_resource_group.this",
                 provider_name=gate.PROVIDER, name="this", values=dict(id=GROUP, name=gate.PLATFORM))
    net = dict(mode="managed", type="azurerm_virtual_network", address="module.network.azurerm_virtual_network.this",
               provider_name=gate.PROVIDER, name="this", values=dict(name="net", resource_group_name=gate.PLATFORM,
               id=GROUP + "/providers/Microsoft.Network/virtualNetworks/net"))
    changes = [dict({k: v for k, v in row.items() if k != "values"},
                    change=dict(actions=["delete"], before=copy.deepcopy(row["values"]), after=None))
               for row in (group, net)]
    return dict(format_version="1.2", terraform_version="1.17.2", complete=True, applyable=True, errored=False,
                variables={k: {"value": v} for k, v in dict(env="dev", project="shopsphere", location="westeurope",
                           subscription_id=PIN, register_resource_providers=False, unique_suffix="").items()},
                prior_state={"values": {"root_module": {"resources": [group],
                             "child_modules": [{"address": "module.network", "resources": [net]}]}}},
                planned_values={"root_module": {}}, resource_changes=changes)


class PlanGate(unittest.TestCase):
    def run_gate(self, data):
        source = data if isinstance(data, str) else json.dumps(data)
        out = io.StringIO()
        with patch.object(sys, "stdin", io.StringIO(source)), patch.object(sys, "argv", ["checker"]), \
             patch.object(gate, "dev_subscription", return_value=PIN), redirect_stdout(out), redirect_stderr(out):
            status = gate.main()
        self.assertNotIn("private-marker", out.getvalue())
        return status

    def test_scoped_full_delete_and_local_identity(self):
        p = plan()
        self.assertEqual(self.run_gate(p), 0)
        p["resource_changes"].append(dict(mode="data", type="azurerm_client_config", name="current",
            address=gate.CLIENT, provider_name=gate.PROVIDER, change=dict(actions=["read"], before=None,
            after=dict(id="abc=", tenant_id=PIN, object_id=PIN, client_id=PIN, subscription_id=PIN))))
        self.assertEqual(self.run_gate(p), 0)
        p["resource_changes"][-1]["change"]["after"]["subscription_id"] = "different"
        self.assertEqual(self.run_gate(p), 2)

    def test_shape_provenance_and_coverage(self):
        for mutate in (
            lambda p: p.update(format_version="2.0"), lambda p: p.update(complete=False),
            lambda p: p.update(errored=True), lambda p: p.update(applyable=False),
            lambda p: p.update(targets=["module.network"]), lambda p: p.update(resource_drift=[{}]),
            lambda p: p.update(action_invocations=[{}]), lambda p: p.update(deferred_changes=[{}]),
            lambda p: p.update(checks=[dict(status="unknown")]),
            lambda p: p["variables"]["env"].update(value="stage"),
            lambda p: p["variables"]["subscription_id"].update(value="other"),
            lambda p: p["resource_changes"].pop(), lambda p: p["resource_changes"].append(p["resource_changes"][1]),
            lambda p: p["planned_values"].clear(),
            lambda p: p["planned_values"].update(p["prior_state"]["values"]),
            lambda p: p["planned_values"]["root_module"].update(unrecognized=[]),
            lambda p: p["resource_changes"][1]["change"].pop("after"),
            lambda p: p["resource_changes"][1]["change"]["before"].update(tags={"unexpected": "private-marker"}),
            lambda p: p["resource_changes"][1].update(previous_address="old"),
            lambda p: p["resource_changes"][1].update(deposed="private-marker"),
            lambda p: p["resource_changes"][1]["change"].update(importing={"id": "private-marker"}),
            lambda p: p["resource_changes"][1]["change"].update(after_unknown={"nested": [True]}),
            lambda p: p["resource_changes"][1].update(provider_name="unreviewed"),
        ):
            with self.subTest(line=mutate.__code__.co_firstlineno):
                p = plan()
                mutate(p)
                self.assertEqual(self.run_gate(p), 2)
        for actions in (["create"], ["update"], ["read"], ["no-op"], ["delete", "create"], ["forget"]):
            p = plan()
            p["resource_changes"][0]["change"]["actions"] = actions
            self.assertEqual(self.run_gate(p), 2)

    def test_unscoped_or_unrecognized_even_if_inventory_and_changes_agree(self):
        for extra in (
            dict(id=GROUP.replace(PIN, "00000000-0000-0000-0000-000000000000")),
            dict(resource_group_name="rg-shopsphere-prod"), dict(tags={"blob": "stshopspheretf056836ea"}),
            dict(scope=[GROUP]), dict(nested=[{"parent_id": {"unscoped": "private-marker"}}]),
            dict(target_resource_ids=[GROUP.replace(gate.PLATFORM, gate.SHARED)]),
            dict(scopes=["/subscriptions/" + PIN]), dict(id=GROUP + "%2fprivate-marker"),
            dict(id=GROUP.replace(gate.PLATFORM, gate.NODES)), dict(name="different"),
        ):
            with self.subTest(extra=extra):
                p = plan()
                row = p["prior_state"]["values"]["root_module"]["child_modules"][0]["resources"][0]
                row["values"].update(extra)
                p["resource_changes"][1]["change"]["before"].update(extra)
                self.assertEqual(self.run_gate(p), 2)
        p = plan()
        p["prior_state"]["values"]["root_module"]["child_modules"][0]["resources"][0]["type"] = "azurerm_kubernetes_cluster"
        p["resource_changes"][1]["type"] = "azurerm_kubernetes_cluster"
        self.assertEqual(self.run_gate(p), 2)

    def test_unreadable_or_ambiguous_documents(self):
        for data in ("", "private-marker", '{"complete":true,"complete":false}', "[]", '{"a":NaN}'):
            self.assertEqual(self.run_gate(data), 2)


if __name__ == "__main__":
    unittest.main()
