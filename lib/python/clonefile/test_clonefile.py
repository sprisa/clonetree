"""Tests the package with the libraries that `zig build python` builds in lib/.
Its temporary directories have to be on a filesystem that can clone. Where they
cannot, tests that clone are skipped, unless CLONETREE_TEST_REQUIRE is set.

Run it with: python3 test_clonefile.py
"""

import errno
import os
import pathlib
import shutil
import sys
import tempfile
import threading
import unittest
from typing import get_args

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import clonefile


class Test(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="clonefile-test-")
        self.addCleanup(shutil.rmtree, self.dir, ignore_errors=True)

    def path(self, name):
        return os.path.join(self.dir, name)

    def write(self, name, data):
        with open(self.path(name), "w") as f:
            f.write(data)

    def read(self, name):
        with open(self.path(name)) as f:
            return f.read()

    def require_cloning(self):
        """Skips the test if cloning does not work here."""
        self.write("probe", "probe")
        try:
            clonefile.clone(self.path("probe"), self.path("probe-clone"))
        except clonefile.Error as err:
            if err.code != "OperationUnsupported" or os.environ.get("CLONETREE_TEST_REQUIRE"):
                raise
            self.skipTest(f"{self.dir} cannot clone")

    def test_every_error_has_a_code(self):
        names = clonefile._error_names()
        self.assertGreater(len(names), 20)
        self.assertEqual(sorted(names), sorted(get_args(clonefile.ErrorCode)))
        self.assertLessEqual(set(clonefile._ERRNOS), set(names))

    def test_clones_a_file(self):
        self.require_cloning()
        self.write("file", "data")
        self.assertIsNone(clonefile.clone(self.path("file"), self.path("copy")))
        self.assertEqual(self.read("copy"), "data")
        self.write("copy", "changed")
        self.assertEqual(self.read("file"), "data")

    def test_clones_a_directory(self):
        self.require_cloning()
        os.makedirs(self.path("src/sub"))
        self.write("src/sub/file", "nested")
        os.symlink("sub/file", self.path("src/link"))
        clonefile.clone(self.path("src"), self.path("copy"))
        self.assertEqual(self.read("copy/sub/file"), "nested")
        self.assertEqual(os.readlink(self.path("copy/link")), "sub/file")

    def test_takes_bytes_and_path_like_paths(self):
        self.require_cloning()
        self.write("file", "data")
        clonefile.clone(os.fsencode(self.path("file")), self.path("bytes"))
        clonefile.clone(pathlib.Path(self.path("file")), pathlib.Path(self.path("path")))
        self.assertEqual(self.read("bytes") + self.read("path"), "datadata")

    def test_never_replaces_anything(self):
        self.require_cloning()
        self.write("file", "data")
        self.write("existing", "keep")
        with self.assertRaises(clonefile.Error) as caught:
            clonefile.clone(self.path("file"), self.path("existing"))
        self.assertEqual(caught.exception.code, "PathAlreadyExists")
        self.assertEqual(caught.exception.errno, errno.EEXIST)
        self.assertEqual(self.read("existing"), "keep")

    def test_lets_other_threads_run(self):
        self.require_cloning()
        os.mkdir(self.path("src"))
        for i in range(200):
            self.write(f"src/{i}", str(i))
        threads = [threading.Thread(target=clonefile.clone, args=(self.path("src"), self.path(f"copy{i}"))) for i in range(8)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        for i in range(8):
            self.assertEqual(self.read(f"copy{i}/199"), "199")

    def test_reports_errors(self):
        with self.assertRaises(clonefile.Error) as caught:
            clonefile.clone(self.path("missing"), self.path("copy"))
        err = caught.exception
        self.assertIsInstance(err, OSError)
        self.assertEqual((err.code, err.errno, err.strerror), ("FileNotFound", errno.ENOENT, "FileNotFound"))
        with self.assertRaises(clonefile.Error) as caught:
            clonefile.clone("a\0b", self.path("copy"))
        self.assertEqual(caught.exception.code, "BadPathName")
        with self.assertRaises(TypeError):
            clonefile.clone(1, self.path("copy"))


if __name__ == "__main__":
    unittest.main()
