"""Run with KOMARI_TEST_PWSH and KOMARI_TEST_AGENT for an isolated native check."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
PWSH = os.environ.get("KOMARI_TEST_PWSH") or shutil.which("pwsh")
AGENT = os.environ.get("KOMARI_TEST_AGENT")


@unittest.skipUnless(PWSH and AGENT, "requires PowerShell and a native agent fixture")
class PowerShellInstallVersions(unittest.TestCase):
    def run_stage(self, *, version="", tags=None, flags=None, proxy="", failure="", binary=None):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            agent_path = root / "komari-agent.exe"
            agent_path.write_bytes(b"previous-agent")
            config = {
                "InstallDir": str(root), "Version": version,
                "Flags": flags or [], "Proxy": proxy, "Failure": failure,
                "Binary": binary or AGENT,
                "Tags": tags if tags is not None else ["v1.4.9", "Snapshot-2612231200", "Snapshot-2612241216"],
                "Installer": str(ROOT / "install.ps1"),
            }
            config_path = root / "config.json"
            config_path.write_text(json.dumps(config))
            harness = root / "harness.ps1"
            harness.write_text(r'''param([string]$ConfigPath)
$ErrorActionPreference = "Stop"
$config = Get-Content $ConfigPath -Raw | ConvertFrom-Json
$source = Get-Content $config.Installer -Raw
$tokens = $null
$errors = $null
[void][System.Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
$InstallDir = $config.InstallDir
$InstallVersion = $config.Version
$GitHubProxy = $config.Proxy
$KomariArgs = @($config.Flags)
$BinaryName = "komari-agent-windows-amd64.exe"
$AgentPath = Join-Path $InstallDir "komari-agent.exe"
function Log-Step($Message) { Write-Host $Message }
function Log-Info($Message) { Write-Host $Message }
function Log-Success($Message) { Write-Host $Message }
function Log-Error($Message) { Write-Host $Message }
function Invoke-WebRequest {
    param($Uri, $OutFile, [switch]$UseBasicParsing, $TimeoutSec, $ErrorAction)
    Add-Content (Join-Path $InstallDir "requests") $Uri
    if ($Uri.EndsWith("/releases.atom")) {
        if ($config.Failure -eq "feed") { throw "fixture feed failure" }
        $entries = @($config.Tags | ForEach-Object {
            '<entry><link href="https://github.com/zv201413/komari-agent_new/releases/tag/' + $_ + '" /></entry>'
        }) -join ""
        return @{ Content = '<feed xmlns="http://www.w3.org/2005/Atom">' + $entries + '</feed>' }
    }
    if ($config.Failure -eq "binary") { throw "fixture download failure" }
    Copy-Item $config.Binary $OutFile
    if ($IsLinux) { & chmod +x $OutFile }
}
function Uninstall-Previous {
    Set-Content (Join-Path $InstallDir "uninstalled") "yes"
    Remove-Item $AgentPath
}
$start = $source.IndexOf("# Default binary and installer")
$end = $source.IndexOf("# Register and start service", $start)
if ($start -lt 0 -or $end -lt 0) { throw "Missing installer stage" }
Invoke-Expression $source.Substring($start, $end - $start)
''')
            result = subprocess.run([PWSH, "-NoProfile", "-File", str(harness), "-ConfigPath", str(config_path)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
            requests = (root / "requests").read_text().splitlines() if (root / "requests").exists() else []
            return result, requests, (root / "uninstalled").exists(), agent_path.read_bytes(), list(root.glob(".agent-download-*"))

    def test_default_snapshot_and_native_new_flags(self):
        result, urls, stopped, data, leftovers = self.run_stage(flags=["--fallback-dns", "2a00:1098:2c::1", "--cgroup-cpu"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(len(urls), 1)
        self.assertIn("/download/v1.5.0/", urls[0])
        self.assertTrue(stopped)
        self.assertNotEqual(data, b"previous-agent")
        self.assertEqual(leftovers, [])

    def test_snapshot_alias_uses_proxy_for_feed_and_binary(self):
        result, urls, stopped, _, _ = self.run_stage(version="snapshot", proxy="https://proxy.test/")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(stopped)
        self.assertTrue(all(url.startswith("https://proxy.test/https://github.com/") for url in urls))
        self.assertIn("/download/Snapshot-2612241216/", urls[1])

    def test_explicit_tag_and_latest_bypass_discovery(self):
        for version, path in [("Snapshot-2612241216", "/download/Snapshot-2612241216/"), ("latest", "/latest/download/")]:
            with self.subTest(version=version):
                result, urls, stopped, _, _ = self.run_stage(version=version)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(stopped)
                self.assertEqual(len(urls), 1)
                self.assertIn(path, urls[0])

    def test_failures_preserve_previous_installation(self):
        cases = [dict(version="snapshot", failure="feed"), dict(failure="binary"), dict(version="snapshot", tags=["v1.4.9", "Snapshot-invalid"])]
        for case in cases:
            with self.subTest(case=case):
                result, _, stopped, data, leftovers = self.run_stage(**case)
                self.assertNotEqual(result.returncode, 0)
                self.assertFalse(stopped)
                self.assertEqual(data, b"previous-agent")
                self.assertEqual(leftovers, [])

    @unittest.skipUnless(Path("/bin/sleep").exists(), "requires a native binary without fork flags")
    def test_unsupported_flags_preserve_previous_installation(self):
        for flag in ["--fallback-dns", "--fallback-dns=2a00:1098:2c::1", "--cgroup-cpu"]:
            with self.subTest(flag=flag):
                result, _, stopped, data, leftovers = self.run_stage(version="v1.4.9", flags=[flag], binary="/bin/sleep")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(b"does not support", result.stdout)
                self.assertFalse(stopped)
                self.assertEqual(data, b"previous-agent")
                self.assertEqual(leftovers, [])


if __name__ == "__main__":
    unittest.main()
