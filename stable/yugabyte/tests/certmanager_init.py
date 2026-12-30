"""Run the rendered init commands on disposable volumes. See tests/README.md."""
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest

import yaml


def openssl(*args):
    subprocess.run(["openssl", *args], check=True, capture_output=True)


class InitCases:
    def setUp(self):
        pod = self.sts["spec"]["template"]["spec"]
        init, = [c for c in pod["initContainers"] if c["name"] == "certmanager-init"]
        self.assertEqual(init["command"][:2], ["/bin/bash", "-c"])
        self.host = self.sts["metadata"]["name"] + "-0"
        fqdn = f"{self.host}.{self.sts['spec']['serviceName']}.test.svc.cluster.local"

        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.dest = self.root / "opt/certs/yugabyte"
        self.source = self.root / "home/yugabyte/cert-manager"
        self.store = self.root / "mnt/disk0/certs"
        for directory in (self.dest.parent, self.source, self.store.parent):
            directory.mkdir(parents=True)
        self.crt = self.store / f"node.{fqdn}.crt"
        self.key = self.store / f"node.{fqdn}.key"
        # Mirror the three mounts without requiring root or touching host paths.
        self.script = init["command"][2]
        for mount in ("/mnt/disk0", "/opt/certs", "/home/yugabyte/cert-manager"):
            self.assertIn(mount, self.script)
            self.script = self.script.replace(mount, str(self.root) + mount)

        openssl("req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                "-nodes", "-subj", "/CN=test-ca", "-days", "1", "-keyout",
                self.root / "ca.key", "-out", self.source / "ca.crt")
        self.issue(1)

    def issue(self, serial):
        openssl("req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                "-nodes", "-subj", "/CN=test-node", "-keyout", self.source / "tls.key",
                "-out", self.root / "node.csr")
        openssl("x509", "-req", "-in", self.root / "node.csr", "-CA", self.source / "ca.crt",
                "-CAkey", self.root / "ca.key", "-set_serial", str(serial), "-days", "1",
                "-out", self.source / "tls.crt")

    def run_init(self, success=True):
        result = subprocess.run(["/bin/bash", "-c", self.script], timeout=10,
                                env=dict(os.environ, HOSTNAME=self.host, NAMESPACE="test"),
                                capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        if success:
            self.assertEqual(self.dest.readlink(), self.store)
            self.assertTrue(os.access(self.store, os.X_OK))
            self.assertNotEqual((self.store / "certs").resolve(), self.store)
            self.assertEqual((self.store / "ca.crt").read_bytes(), (self.source / "ca.crt").read_bytes())
            for path in (self.store / "ca.crt", self.crt, self.key):
                self.assertTrue(stat.S_ISREG(path.lstat().st_mode))
                self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
                self.assertTrue(path.read_bytes())

    def test_retry_on_same_volumes(self):
        self.run_init()
        for _ in range(3):
            self.run_init()
        self.assertEqual(self.crt.read_bytes(), (self.source / "tls.crt").read_bytes())
        self.assertTrue(self.key.read_bytes() == (self.source / "tls.key").read_bytes(),
                        "on-disk key differs from the projected key")

    def test_repair_old_self_link_on_retained_disk(self):
        # A new Pod has a fresh emptyDir but can inherit the damaged disk.
        self.store.mkdir()
        (self.store / "certs").symlink_to(self.store)
        self.store.chmod(0o2600)
        self.run_init()

    def test_retry_after_link_creation_before_first_copy(self):
        # A failed first run can leave just the directory and link in place.
        self.store.mkdir()
        self.dest.symlink_to(self.store)
        self.run_init()

    def test_leave_unrelated_link_and_target_alone(self):
        self.store.mkdir()
        other = self.root / "other"
        other.mkdir(mode=0o750)
        before = other.stat().st_mode
        link = self.store / "certs"
        link.symlink_to(other)
        self.run_init()
        self.assertEqual(link.readlink(), other)
        self.assertEqual(other.stat().st_mode, before)

    def test_rotate_on_next_init(self):
        self.run_init()
        old = self.crt.read_bytes()
        self.issue(2)
        self.run_init()
        self.assertNotEqual(self.crt.read_bytes(), old)
        self.assertEqual(self.crt.read_bytes(), (self.source / "tls.crt").read_bytes())
        self.assertTrue(self.key.read_bytes() == (self.source / "tls.key").read_bytes(),
                        "on-disk key differs from the projected key")

    def test_reuse_existing_pair_and_restrict_permissions(self):
        self.run_init()
        original = self.crt.read_bytes(), self.key.read_bytes()
        self.key.chmod(0o660)
        for name in ("tls.crt", "tls.key"):
            (self.source / name).write_bytes(b"")
        self.run_init()
        self.assertTrue((self.crt.read_bytes(), self.key.read_bytes()) == original)
        self.key.unlink()
        self.run_init(success=False)

    def test_invalid_projection_requires_valid_fallback(self):
        self.run_init()
        original = self.crt.read_bytes(), self.key.read_bytes()
        (self.source / "tls.crt").write_bytes(b"invalid")
        self.run_init()
        self.assertTrue((self.crt.read_bytes(), self.key.read_bytes()) == original)
        self.crt.write_bytes(b"also invalid")
        self.run_init(success=False)
        self.crt.unlink()
        self.run_init(success=False)

    def test_unexpected_mount_destination(self):
        self.dest.symlink_to(self.root / "missing")
        self.run_init(success=False)
        self.assertEqual(self.dest.readlink(), self.root / "missing")
        self.dest.unlink()
        self.dest.mkdir()
        self.run_init(success=False)
        self.assertEqual(list(self.dest.iterdir()), [])

    def test_reject_symlinks_before_copy(self):
        target = self.root / "sentinel"
        target.write_bytes(b"untouched")
        self.store.mkdir()
        for path in (self.store / "ca.crt", self.crt, self.key):
            path.symlink_to(target)
            self.run_init(success=False)
            self.assertEqual(target.read_bytes(), b"untouched")
            path.unlink()

    def test_reject_redirected_store_and_non_regular_key(self):
        self.store.symlink_to(self.root)
        self.run_init(success=False)
        self.assertFalse((self.root / "ca.crt").exists())
        self.store.unlink()
        self.store.mkdir()
        self.key.mkdir()
        self.run_init(success=False)
        self.assertEqual(list(self.key.iterdir()), [])

    def test_missing_projected_key_fails_even_with_an_old_key(self):
        self.run_init()
        self.issue(2)
        self.dest.unlink()  # Isolate the failed copy from the same-Pod retry case.
        (self.source / "tls.key").unlink()
        self.run_init(success=False)


class Master(InitCases, unittest.TestCase):
    pass


class TServer(InitCases, unittest.TestCase):
    pass


if __name__ == "__main__":
    if os.geteuid() == 0:
        sys.exit("Run as a non-root user to exercise directory search permissions.")
    sets = {doc["metadata"]["name"]: doc for doc in yaml.safe_load_all(sys.stdin)
            if doc and doc["kind"] == "StatefulSet"}
    Master.sts = sets["yb-master"]
    TServer.sts = sets["yb-tserver"]
    unittest.main()
