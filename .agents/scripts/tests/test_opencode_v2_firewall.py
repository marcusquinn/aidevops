#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""Focused unit tests for the opt-in opencode2 host firewall helper (GH#43200)."""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess  # nosec B404 -- executes local helper script under test
import sys
import tempfile
import unittest
from unittest.mock import patch


BASH = shutil.which("bash") or "bash"
SCRIPTS_DIR = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "opencode_v2_firewall", SCRIPTS_DIR / "opencode_v2_firewall.py"
)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError("Failed to load opencode_v2_firewall.py module spec")
fw_module = importlib.util.module_from_spec(SPEC)
sys.modules["opencode_v2_firewall"] = fw_module
SPEC.loader.exec_module(fw_module)


SAMPLE_IFCONFIG_MACOS = """lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384
\tinet 127.0.0.1 netmask 0xff000000
en0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
\tinet 192.168.1.42 netmask 0xffffff00 broadcast 192.168.1.255
utun3: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1380
\tinet6 fe80::1%utun3 prefixlen 64 scopeid 0x10
utun5: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1280
\tinet 100.77.12.34 --> 100.77.12.34 netmask 0xffff0000
"""

SAMPLE_IP_ADDR_LINUX = """1: lo    inet 127.0.0.1/8 scope host lo
2: eth0    inet 10.0.0.15/24 brd 10.0.0.255 scope global eth0
3: wt0    inet 100.64.18.9/16 scope global wt0
"""

SAMPLE_PF_CONF = """scrub-anchor "com.apple/*"
nat-anchor "com.apple/*"
rdr-anchor "com.apple/*"
anchor "com.apple/*"
load anchor "com.apple" from "/etc/pf.anchors/com.apple"
"""


class FirewallHelperTests(unittest.TestCase):
    def setUp(self) -> None:
        root = Path(os.environ.get("AIDEVOPS_TEMP_DIR", Path.home() / ".aidevops/.agent-workspace/tmp"))
        root.mkdir(parents=True, exist_ok=True)
        self.temporary = tempfile.TemporaryDirectory(dir=root)
        self.addCleanup(self.temporary.cleanup)
        self.base = Path(self.temporary.name)
        self.home = self.base / "home"
        self.etc = self.base / "etc"
        (self.home / ".aidevops/runtimes/opencode-v2/state/opencode").mkdir(parents=True)
        (self.etc / "pf.anchors").mkdir(parents=True)
        (self.etc / "nftables.d").mkdir(parents=True)
        self.pf_conf = self.etc / "pf.conf"
        self.pf_conf.write_text(SAMPLE_PF_CONF, encoding="utf-8")
        self.service_json = self.home / ".aidevops/runtimes/opencode-v2/state/opencode/service.json"
        self.service_json.write_text(
            json.dumps({"url": "http://0.0.0.0:4097", "port": 4097, "pid": 12345}),
            encoding="utf-8",
        )

    def _macos_mgr(self) -> fw_module.FirewallManager:
        return fw_module.FirewallManager(
            fw_module.FirewallConfig(
                home=self.home,
                platform="darwin",
                pf_conf=self.pf_conf,
                pf_anchor=self.etc / "pf.anchors" / fw_module.PF_ANCHOR_NAME,
                nft_file=self.etc / "nftables.d/aidevops-opencode2.nft",
            )
        )

    def test_interface_detection_and_validation(self) -> None:
        self.assertEqual(fw_module.parse_macos_mesh_interfaces(SAMPLE_IFCONFIG_MACOS), ["utun5"])
        self.assertEqual(fw_module.parse_linux_mesh_interfaces(SAMPLE_IP_ADDR_LINUX), ["wt0"])
        with self.assertRaisesRegex(RuntimeError, "Invalid interface"):
            fw_module.validate_interface("utun5; rm -rf /")
        with self.assertRaisesRegex(RuntimeError, "Invalid interface"):
            fw_module.validate_interface("--dry-run")
        with self.assertRaisesRegex(RuntimeError, "Invalid interface"):
            fw_module.validate_interface(".hidden")
        with self.assertRaisesRegex(RuntimeError, "loopback"):
            fw_module.validate_interface("lo0")
        with self.assertRaisesRegex(RuntimeError, "Port must be"):
            fw_module.validate_port(80)
        # Unbalanced pf.conf markers must fail closed rather than truncating unrelated rules.
        with self.assertRaisesRegex(RuntimeError, "unclosed"):
            fw_module.strip_pf_managed_block(f"{SAMPLE_PF_CONF}\n{fw_module.PF_BEGIN_MARKER}\nanchor x\n")
        with self.assertRaisesRegex(RuntimeError, "stray"):
            fw_module.strip_pf_managed_block(f"{SAMPLE_PF_CONF}\n{fw_module.PF_END_MARKER}\n")

    def test_refuses_symlinked_service_json(self) -> None:
        outside = self.base / "outside.json"
        outside.write_text('{"port": 4097}', encoding="utf-8")
        self.service_json.unlink()
        self.service_json.symlink_to(outside)
        mgr = self._macos_mgr()
        with self.assertRaisesRegex(RuntimeError, "symlinked"):
            mgr.read_service_port()

    def test_macos_pf_dry_run_makes_no_changes(self) -> None:
        mgr = self._macos_mgr()
        with patch.object(
            fw_module, "run_cmd", return_value=argparse.Namespace(returncode=0, stdout=SAMPLE_IFCONFIG_MACOS, stderr="")
        ), patch.object(fw_module.shutil, "which", return_value="/sbin/ifconfig"):
            preview = mgr.enable(dry_run=True)
        self.assertTrue(preview["dry_run"])
        self.assertEqual(preview["backend"], "pf")
        self.assertEqual(preview["port"], 4097)
        self.assertEqual(preview["interface"], "utun5")
        self.assertIn("pass in quick on lo0 proto tcp from any to any port 4097", str(preview["rules"]))
        self.assertIn("pass in quick on utun5 proto tcp from any to any port 4097", str(preview["rules"]))
        self.assertIn("block drop in quick proto tcp from any to any port 4097", str(preview["rules"]))
        self.assertFalse(mgr.pf_anchor.exists())
        self.assertEqual(self.pf_conf.read_text(encoding="utf-8"), SAMPLE_PF_CONF)

    def test_macos_pf_enable_preserves_unrelated_edits_and_never_calls_pfctl_d(self) -> None:
        mgr = self._macos_mgr()
        calls: list[tuple[str, ...]] = []
        anchor_loaded = {"value": False}

        def fake_run(*args: str, check: bool = True, input_text: str | None = None):
            calls.append(args)
            if args == ("ifconfig",):
                return argparse.Namespace(returncode=0, stdout=SAMPLE_IFCONFIG_MACOS, stderr="")
            if args[:3] == ("pfctl", "-s", "info"):
                return argparse.Namespace(
                    returncode=0,
                    stdout="Status: Enabled for 0 days\n" if anchor_loaded["value"] else "Status: Disabled\n",
                    stderr="",
                )
            if args[:2] == ("pfctl", "-E"):
                anchor_loaded["value"] = True
                return argparse.Namespace(returncode=0, stdout="Token : 987654321\n", stderr="")
            if args[:4] == ("pfctl", "-a", fw_module.PF_ANCHOR_NAME, "-sr"):
                return argparse.Namespace(
                    returncode=0,
                    stdout="pass in quick on lo0 proto tcp from any to any port = 4097\n" if anchor_loaded["value"] else "",
                    stderr="",
                )
            if args[:4] == ("pfctl", "-a", fw_module.PF_ANCHOR_NAME, "-F"):
                anchor_loaded["value"] = False
            return argparse.Namespace(returncode=0, stdout="", stderr="")

        with patch.object(fw_module, "run_cmd", side_effect=fake_run), patch.object(
            fw_module.shutil, "which", return_value="/sbin/pfctl"
        ), patch.object(fw_module.os, "geteuid", return_value=0), patch.object(mgr, "_audit"):
            enabled = mgr.enable()
            self.assertTrue(enabled["enabled"])
            self.assertFalse(enabled["drifted"])
            self.assertTrue(mgr.pf_anchor.is_file())
            self.assertIn(fw_module.PF_BEGIN_MARKER, self.pf_conf.read_text(encoding="utf-8"))

            # Post-reboot state: anchor rules loaded in pf.conf, but pf Status: Disabled -> enabled must be False.
            anchor_loaded["value"] = False
            post_reboot = mgr.status()
            self.assertFalse(post_reboot["rules_loaded"])
            self.assertFalse(post_reboot["enabled"])
            anchor_loaded["value"] = True

            # Simulate an unrelated user/OS rule added later to pf.conf.
            self.pf_conf.write_text(
                self.pf_conf.read_text(encoding="utf-8") + "\n# custom user rule\n",
                encoding="utf-8",
            )

            # Simulate utun and port drift detection in status().
            self.service_json.write_text(json.dumps({"port": 4999}), encoding="utf-8")
            drifted = mgr.status()
            self.assertTrue(drifted["port_drift"])
            self.assertTrue(drifted["drifted"])

            disabled = mgr.disable()
            self.assertFalse(disabled["enabled"])
            self.assertTrue(disabled["removed"])
            self.assertFalse(mgr.pf_anchor.exists())
            final_conf = self.pf_conf.read_text(encoding="utf-8")
            self.assertNotIn(fw_module.PF_BEGIN_MARKER, final_conf)
            self.assertIn("# custom user rule", final_conf)
            self.assertIn('load anchor "com.apple"', final_conf)

        self.assertNotIn(("pfctl", "-d"), calls)
        self.assertIn(("pfctl", "-X", "987654321"), calls)

    def test_macos_system_etc_symlink_allowed_while_target_symlink_refused(self) -> None:
        if os.uname().sysname == "Darwin" and Path("/etc").is_symlink():
            self.assertTrue(fw_module._is_verified_macos_etc_symlink(Path("/etc")))
            fw_module._refuse_symlinks(Path("/etc/pf.conf"))
        link_target = self.base / "pf-evil.conf"
        link_target.write_text("", encoding="utf-8")
        sym = self.etc / "pf-sym.conf"
        sym.symlink_to(link_target)
        with self.assertRaisesRegex(RuntimeError, "Refusing symlinked path"):
            fw_module._refuse_symlinks(sym)

    def test_macos_pf_syntax_failure_blocks_pf_conf_write(self) -> None:
        mgr = self._macos_mgr()

        def fail_pfctl_nf(*args: str, check: bool = True, input_text: str | None = None):
            if args == ("ifconfig",):
                return argparse.Namespace(returncode=0, stdout=SAMPLE_IFCONFIG_MACOS, stderr="")
            if args[:2] == ("pfctl", "-nf"):
                raise RuntimeError("pfctl failed (exit 1): syntax error")
            return argparse.Namespace(returncode=0, stdout="", stderr="")

        with patch.object(fw_module, "run_cmd", side_effect=fail_pfctl_nf), patch.object(
            fw_module.shutil, "which", return_value="/sbin/pfctl"
        ), patch.object(fw_module.os, "geteuid", return_value=0):
            with self.assertRaisesRegex(RuntimeError, "syntax error"):
                mgr.enable()
        self.assertEqual(self.pf_conf.read_text(encoding="utf-8"), SAMPLE_PF_CONF)
        self.assertFalse(mgr.pf_anchor.exists())

    def test_linux_nft_and_ufw_roundtrip(self) -> None:
        nft_mgr = fw_module.FirewallManager(
            fw_module.FirewallConfig(
                home=self.home,
                platform="linux",
                nft_file=self.etc / "nftables.d/aidevops-opencode2.nft",
                backend_override="nft",
            )
        )
        nft_calls: list[tuple[str, ...]] = []
        table_exists = {"value": False}

        def fake_nft(*args: str, check: bool = True, input_text: str | None = None):
            nft_calls.append(args)
            if args[:2] == ("ip", "-o"):
                return argparse.Namespace(returncode=0, stdout=SAMPLE_IP_ADDR_LINUX, stderr="")
            if args[:2] == ("nft", "list"):
                return argparse.Namespace(returncode=0 if table_exists["value"] else 1, stdout="", stderr="")
            if args[:2] == ("nft", "-f"):
                table_exists["value"] = True
            if args[:2] == ("nft", "delete"):
                table_exists["value"] = False
            return argparse.Namespace(returncode=0, stdout="", stderr="")

        with patch.object(fw_module, "run_cmd", side_effect=fake_nft), patch.object(
            fw_module.shutil, "which", return_value="/usr/sbin/nft"
        ), patch.object(fw_module.os, "geteuid", return_value=0), patch.object(nft_mgr, "_audit"):
            res = nft_mgr.enable()
            self.assertTrue(res["enabled"])
            self.assertEqual(res["configured_interface"], "wt0")
            self.assertIn('iifname "wt0" tcp dport 4097 accept', nft_mgr.nft_file.read_text(encoding="utf-8"))

            # Non-root nft permission error reports rules_loaded=None (not False).
            with patch.object(
                fw_module,
                "run_cmd",
                return_value=argparse.Namespace(returncode=1, stdout="", stderr="Operation not permitted"),
            ), patch.object(fw_module.os, "geteuid", return_value=1000):
                nonroot_st = nft_mgr.status()
                self.assertIsNone(nonroot_st["rules_loaded"])
                self.assertTrue(nonroot_st["enabled"])

            off = nft_mgr.disable()
            self.assertFalse(off["enabled"])
            self.assertFalse(nft_mgr.nft_file.exists())

        self.assertIn(("nft", "delete", "table", "inet", fw_module.NFT_TABLE_NAME), nft_calls)

        # UFW insert-1 rule ordering puts lo + mesh ahead of deny; empty ruleset omits insert 1 on first deny.
        ufw_cmds = fw_module.render_ufw_commands(4097, "wt0", has_existing_rules=True)
        self.assertEqual(ufw_cmds[0][:4], ["ufw", "insert", "1", "deny"])
        self.assertEqual(ufw_cmds[1][:6], ["ufw", "insert", "1", "allow", "in", "on"])
        self.assertEqual(ufw_cmds[2][:7], ["ufw", "insert", "1", "allow", "in", "on", "lo"])
        ufw_empty_cmds = fw_module.render_ufw_commands(4097, "wt0", has_existing_rules=False)
        self.assertEqual(ufw_empty_cmds[0][:3], ["ufw", "deny", "in"])
        self.assertEqual(ufw_empty_cmds[1][:4], ["ufw", "insert", "1", "allow"])
        ufw_out = "[ 1] 22/tcp ALLOW IN Anywhere\n[ 2] 4097/tcp on lo ALLOW IN Anywhere # aidevops-opencode2\n[ 3] 4097/tcp DENY IN Anywhere # aidevops-opencode2\n"
        self.assertEqual(fw_module.parse_ufw_tagged_rule_numbers(ufw_out), [3, 2])

        # Inactive UFW must fail closed rather than recording enabled=True.
        ufw_mgr = fw_module.FirewallManager(
            fw_module.FirewallConfig(home=self.home, platform="linux", backend_override="ufw")
        )
        with patch.object(
            fw_module,
            "run_cmd",
            side_effect=lambda *a, **kw: argparse.Namespace(
                returncode=0,
                stdout=SAMPLE_IP_ADDR_LINUX if a[:2] == ("ip", "-o") else "Status: inactive\n",
                stderr="",
            ),
        ), patch.object(fw_module.shutil, "which", return_value="/usr/sbin/ufw"), patch.object(
            fw_module.os, "geteuid", return_value=0
        ):
            with self.assertRaisesRegex(RuntimeError, "UFW is inactive"):
                ufw_mgr.enable()

    def test_cli_dispatch_via_opencode_runtime_switch_helper(self) -> None:
        helper = SCRIPTS_DIR / "opencode-runtime-switch-helper.sh"
        env = {**os.environ, "HOME": str(self.home)}
        proc = subprocess.run(  # nosec B603 -- fixed local helper script and synthetic HOME
            [BASH, str(helper), "firewall", "enable", "--interface", "utun5", "--dry-run", "--json"],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        data = json.loads(proc.stdout)
        self.assertTrue(data["dry_run"])
        self.assertEqual(data["port"], 4097)
        self.assertEqual(data["interface"], "utun5")


if __name__ == "__main__":
    unittest.main()
