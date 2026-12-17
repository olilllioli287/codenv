import importlib.util
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch, MagicMock
from urllib.error import HTTPError

spec = importlib.util.spec_from_file_location(
    "adapter", Path(__file__).with_name("vocab-adapter-template.py"))
adapter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(adapter)


class AdapterTests(unittest.TestCase):
    @patch.object(adapter.time, "sleep")
    @patch.object(adapter, "urlopen")
    def test_limit(self, fetch, sleep):
        def read(size=-1):
            self.assertTrue(0 < size <= 65536)
            return bytes(size)
        fetch.return_value.__enter__.return_value.read.side_effect = read
        with self.assertRaises(ValueError):
            adapter.request(None)

    @patch.object(adapter, "request", return_value=b"audio")
    def test_paths_and_cleanup(self, request):
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp) / "cache"
            cache.mkdir()
            link = cache / "link"
            link.symlink_to(tmp)
            for path in [cache / "../outside", link / "other"]:
                with self.subTest(path=path), self.assertRaises(ValueError):
                    adapter.download(None, path, cache=cache)
            request.assert_not_called()
            stream = tempfile.NamedTemporaryFile(dir=cache, delete=False)
            with patch.object(tempfile, "NamedTemporaryFile", return_value=stream), \
                    patch.object(stream, "write", side_effect=OSError), self.assertRaises(OSError):
                adapter.download(None, cache / "audio", cache=cache)
            self.assertFalse(Path(stream.name).exists())
            with patch.object(os, "replace", side_effect=OSError), self.assertRaises(OSError):
                adapter.download(None, cache / "audio", cache=cache)
            self.assertEqual(list(cache.iterdir()), [link])

    def test_alias(self):
        with tempfile.TemporaryDirectory() as tmp:
            run = Path(tmp) / "alias/run"
            run.parent.mkdir()
            run.symlink_to(Path(adapter.__file__).resolve())
            with patch.object(adapter.sys, "argv", [str(run), "sync", "--cache", tmp]), \
                    patch.object(adapter, "__file__", str(run)), \
                    patch.object(adapter, "credentials", return_value={}), \
                    patch.object(adapter, "sync", return_value=[]) as sync:
                adapter.main()
                sync.assert_called_once_with(Path(tmp), {}, "alias")

    def test_credentials(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, VOCAB_TOKEN="fake"):
            root = Path(tmp)
            self.assertEqual(adapter.credentials(root), {"token": "fake"})
            path = root / "credentials.json"
            path.write_text("{}")
            path.chmod(0o644)
            with self.assertRaises(PermissionError):
                adapter.credentials(root)
            path.chmod(0o600)
            self.assertEqual(adapter.credentials(root), {})

    @patch.object(adapter.time, "sleep")
    @patch.object(adapter, "urlopen")
    def test_download(self, fetch, sleep):
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp)
            path = cache / "audio"
            fetch.return_value.__enter__.return_value.read.side_effect = [b"sound", b""]
            adapter.download(None, path, cache=cache)
            adapter.download(None, path, cache=cache)
            self.assertEqual(path.read_bytes(), b"sound")
            fetch.assert_called_once()
            self.assertTrue(0.8 <= sleep.call_args.args[0] <= 1.5)
            for code in (401, 403):
                fetch.side_effect = HTTPError("", code, "", {}, MagicMock())
                with self.assertRaises(SystemExit) as result:
                    adapter.request(None)
                self.assertEqual(result.exception.code, 77)


if __name__ == "__main__":
    unittest.main()
