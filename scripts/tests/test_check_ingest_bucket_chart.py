"""Tests for scripts/check-ingest-bucket-chart.py's download retries."""

import importlib.util
import io
import sys
import unittest
import urllib.error
from email.message import Message
from pathlib import Path
from types import ModuleType
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "check-ingest-bucket-chart.py"
URL = "https://example.com/crd.yaml"


def load() -> ModuleType:
    """Import scripts/check-ingest-bucket-chart.py."""
    spec = importlib.util.spec_from_file_location("check_ingest_bucket_chart", SCRIPT)
    if spec is None or spec.loader is None:
        msg = f"cannot load {SCRIPT}"
        raise ImportError(msg)
    module = importlib.util.module_from_spec(spec)
    sys.modules["check_ingest_bucket_chart"] = module
    spec.loader.exec_module(module)
    return module


cib = load()


def http_error(code: int) -> urllib.error.HTTPError:
    """Make the error urlopen raises for `code`."""
    return urllib.error.HTTPError(URL, code, "no", Message(), None)


class FetchTest(unittest.TestCase):
    """fetch() with a stub urlopen and no waiting."""

    def run_fetch(self, *answers: object) -> tuple[bytes | None, int, list[int]]:
        """Return the body (None if it gave up), the requests and the waits."""
        with (
            mock.patch.object(
                cib.urllib.request, "urlopen", side_effect=answers
            ) as get,
            mock.patch.object(cib.time, "sleep") as sleep,
        ):
            try:
                body = cib.fetch(URL)
            except SystemExit:
                body = None
        return body, get.call_count, [call.args[0] for call in sleep.call_args_list]

    def test_tries_again_after_a_server_error_or_a_dropped_connection(self) -> None:
        """A 503, a 429, a refused connection and a timeout are temporary."""
        for error in (
            http_error(503),
            http_error(429),
            urllib.error.URLError("refused"),
            TimeoutError(),
        ):
            with self.subTest(error=error):
                self.assertEqual(
                    self.run_fetch(error, io.BytesIO(b"crd")), (b"crd", 2, [5])
                )

    def test_gives_up_after_five_attempts(self) -> None:
        """The waits grow, and none follows the last attempt."""
        self.assertEqual(
            self.run_fetch(*[http_error(503)] * 5), (None, 5, [5, 10, 20, 40])
        )

    def test_a_missing_file_fails_at_once(self) -> None:
        """A 404 won't go away."""
        self.assertEqual(self.run_fetch(http_error(404)), (None, 1, []))


if __name__ == "__main__":
    unittest.main()
