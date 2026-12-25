"""Tests the package with the libraries that `zig build python` builds in lib/.
Its temporary directories have to be on a filesystem that can clone. Where they
cannot, tests that clone are skipped, unless CLONETREE_TEST_REQUIRE is set.

Run it with: python3 test_clonetree.py
"""

import errno
import os
import shutil
import signal
import sys
import tempfile
import threading
import unittest
from typing import get_args

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import clonetree


class Test(unittest.TestCase):
    def project(self, subdirs=10, files=20):
        """A new project in the temporary directory, with README.md and
        subdirs * files files in src. Returns a function for paths in it."""
        dir = tempfile.mkdtemp(prefix="clonetree-test-")
        self.addCleanup(shutil.rmtree, dir, ignore_errors=True)
        with open(os.path.join(dir, "README.md"), "w") as f:
            f.write("readme")
        for d in range(subdirs):
            os.makedirs(os.path.join(dir, f"src/sub-{d}"))
            for i in range(d * files, (d + 1) * files):
                with open(os.path.join(dir, f"src/sub-{d}/file-{i}"), "w") as f:
                    f.write(str(i))
        return lambda name="": os.path.join(dir, name) if name else dir

    def require_cloning(self, p):
        """Skips the test if cloning does not work in the project."""
        try:
            clonetree.new(p(), "probe")
        except clonetree.Error as err:
            if err.code != "OperationUnsupported" or os.environ.get("CLONETREE_TEST_REQUIRE"):
                raise
            self.skipTest(f"{p()} cannot clone")
        clonetree.delete(p(), "probe")

    def assert_all_or_nothing(self, snapshot, failed):
        """Checks that there is all of the snapshot, or none of it if it
        failed. The large project's last file is src/sub-39/file-19999."""
        complete = os.path.exists(os.path.join(snapshot, "src/sub-39/file-19999"))
        if failed:
            self.assertTrue(complete or not os.path.exists(snapshot), f"part of {snapshot} is left")
        else:
            self.assertTrue(complete, f"{snapshot} is incomplete")

    def test_every_error_has_a_code(self):
        names = clonetree._error_names()
        self.assertGreater(len(names), 20)
        self.assertEqual(sorted(names), sorted(get_args(clonetree.ErrorCode)))
        self.assertLessEqual(set(clonetree._ERRNOS), set(names))

    def test_creates_lists_measures_and_deletes(self):
        p = self.project()
        self.require_cloning(p)

        reports = []
        created = clonetree.new(p(), "feature", progress=reports.append)
        snapshot = clonetree.Snapshot(id="feature", path=p("clonetree/feature.clonetree"))
        self.assertEqual(created.snapshot, snapshot)
        self.assertEqual(created.entries, 213)  # 200 files, 10 + 1 directories, README.md and the root.
        self.assertGreater(created.size, 0)
        with open(p("clonetree/feature.clonetree/src/sub-3/file-63")) as f:
            self.assertEqual(f.read(), "63")
        self.assertTrue(reports, "no progress")
        self.assertEqual((reports[-1].cloned, reports[-1].total), (created.entries, created.entries))
        self.assertIn(reports[-1].phase, get_args(clonetree.Phase))

        self.assertEqual(clonetree.list(p()), [snapshot])

        measured = []
        infos = clonetree.info(p(), progress=measured.append)
        self.assertEqual(len(infos), 1)
        self.assertEqual(infos[0].snapshot, snapshot)
        self.assertEqual((infos[0].state, infos[0].entries, infos[0].size), ("done", created.entries, created.size))
        self.assertIsInstance(infos[0].private_size, int)
        self.assertGreaterEqual(infos[0].elapsed, 0)
        self.assertEqual(measured[-1], infos)
        self.assertIsNone(clonetree.info(p(), size_only=True)[0].private_size)

        removed = []
        clonetree.delete(p(), "feature", progress=removed.append)
        self.assertGreaterEqual(removed[-1], created.entries)
        self.assertFalse(os.path.exists(snapshot.path))
        self.assertEqual(clonetree.list(p()), [])

    def test_finds_what_uses_the_most_in_a_snapshot(self):
        p = self.project()
        self.require_cloning(p)
        clonetree.new(p(), "x")
        clonetree.new(p(), "x", dir=p("other"))
        for snapshot in ("clonetree/x.clonetree", "other/x.clonetree"):
            os.mkdir(p(f"{snapshot}/out"))
            files = [(f"out/{i}", 256 << 10) for i in range(12)] + [("README.md", 1 << 20)]
            for name, size in files:
                with open(p(f"{snapshot}/{name}"), "w") as f:
                    f.write("x" * size)
                    f.flush()
                    os.fsync(f.fileno())
        usage = clonetree.usage(p(), "x")
        self.assertGreaterEqual(usage.private_size, 4 << 20)
        self.assertEqual(
            usage.entries,
            [
                clonetree.UsageEntry("out", True, 3 << 20, 3 << 20),
                clonetree.UsageEntry("README.md", False, 1 << 20, 0),
            ],
        )
        # It is not known where the project is.
        self.assertEqual([e.missing_size for e in clonetree.usage(p("other"), "x").entries], [None, None])
        with self.assertRaises(clonetree.Error) as caught:
            clonetree.usage(p(), "missing")
        self.assertEqual(caught.exception.code, "FileNotFound")

    def test_compacts(self):
        p = self.project()
        self.require_cloning(p)
        clonetree.new(p(), "x")
        copy = p("clonetree/x.clonetree/same")
        for name in (p("same"), copy):
            with open(name, "w") as f:
                f.write("s" * (1 << 20))
                f.flush()
                os.fsync(f.fileno())
        want = [clonetree.CompactedSnapshot("x", 1, 1 << 20, [clonetree.CompactedEntry("same", False, 1 << 20)])]
        self.assertEqual(clonetree.compact(p(), dry_run=True), want)
        self.assertEqual(clonetree.compact(p()), want)
        self.assertEqual(clonetree.compact(p()), [])
        with open(copy) as f:
            self.assertEqual(f.read(), "s" * (1 << 20))

        os.makedirs(p("other/x.clonetree"))
        with self.assertRaises(clonetree.Error) as caught:
            clonetree.compact(p("other"))
        self.assertEqual(caught.exception.code, "OperationUnsupported")

    def test_creates_in_another_directory(self):
        p = self.project()
        self.require_cloning(p)
        created = clonetree.new(p(), "x", dir=p("elsewhere"))
        self.assertEqual(created.snapshot.path, p("elsewhere/x.clonetree"))
        self.assertTrue(os.path.exists(p("elsewhere/x.clonetree/README.md")))
        self.assertEqual(clonetree.list(p("elsewhere")), [created.snapshot])

    def test_cancels(self):
        p = self.project()
        self.require_cloning(p)
        canceled = clonetree.Cancel()
        canceled.cancel()
        self.assertTrue(canceled.is_canceled())
        with self.assertRaises(clonetree.Error) as caught:
            clonetree.new(p(), "x", cancel=canceled)
        self.assertEqual((caught.exception.code, caught.exception.errno), ("Canceled", errno.ECANCELED))
        self.assertFalse(os.path.exists(p("clonetree/x.clonetree")))

        # While it runs. This project is large enough that it is usually still
        # cloning at the first report, but it may finish before it sees the
        # cancel. Either way, there is all of the snapshot or none of it.
        big = self.project(40, 500)
        cancel = clonetree.Cancel()
        try:
            clonetree.new(big(), "y", cancel=cancel, progress=lambda _: cancel.cancel())
            failed = False
        except clonetree.Error as err:
            self.assertEqual((err.code, err.left_behind), ("Canceled", False))
            failed = True
        self.assert_all_or_nothing(big("clonetree/y.clonetree"), failed)

    def test_a_raising_callback_cancels_and_is_raised(self):
        p = self.project(40, 500)
        self.require_cloning(p)
        stop = ValueError("stop")
        calls = []

        def progress(p):
            calls.append(p)
            raise stop

        with self.assertRaises(ValueError) as caught:
            clonetree.new(p(), "x", progress=progress)
        self.assertIs(caught.exception, stop)
        self.assertEqual(len(calls), 1)
        self.assert_all_or_nothing(p("clonetree/x.clonetree"), True)

    def test_ctrl_c_cancels(self):
        p = self.project(40, 500)
        self.require_cloning(p)
        with self.assertRaises(KeyboardInterrupt):
            clonetree.new(p(), "x", progress=lambda _: os.kill(os.getpid(), signal.SIGINT))
        self.assert_all_or_nothing(p("clonetree/x.clonetree"), True)

    def test_reports_errors_with_their_paths(self):
        p = self.project(0, 0)
        with self.assertRaises(clonetree.Error) as caught:
            clonetree.new(p(), "not valid")
        err = caught.exception
        self.assertIsInstance(err, OSError)
        self.assertEqual((err.code, err.filename, err.errno, err.left_behind), ("InvalidId", "not valid", errno.EINVAL, False))
        self.assertEqual(str(err), f"[Errno {errno.EINVAL}] InvalidId: 'not valid'")

        with self.assertRaises(clonetree.Error) as caught:
            clonetree.delete(p(), "missing")
        self.assertEqual(caught.exception.code, "FileNotFound")
        self.assertTrue(caught.exception.filename.endswith("missing.clonetree"), str(caught.exception))

        self.assertEqual(clonetree.list(p("missing")), [])
        with self.assertRaises(clonetree.Error) as caught:
            clonetree.list("a\0b")
        self.assertEqual(caught.exception.code, "BadPathName")
        with self.assertRaises(clonetree.Error) as caught:
            clonetree.new(p(), "a\0b")
        self.assertEqual(caught.exception.code, "InvalidId")
        with self.assertRaises(TypeError):
            clonetree.new(p(), 1)

    def test_lets_other_threads_run(self):
        p = self.project()
        self.require_cloning(p)
        created = []
        threads = [threading.Thread(target=lambda i=i: created.append(clonetree.new(p(), f"s{i}"))) for i in range(6)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual([c.entries for c in created], [213] * 6)
        self.assertEqual(len(clonetree.list(p())), 6)


if __name__ == "__main__":
    unittest.main()
