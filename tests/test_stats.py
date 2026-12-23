import json
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "capstone"))
import stats  # noqa: E402


def broken():
    raise RuntimeError("no route to DynamoDB")


class RespondTest(unittest.TestCase):
    def test_stats_shows_the_count_and_the_server(self):
        status, body = stats.respond("/stats", lambda: 42, "i-abc")
        self.assertEqual((status, json.loads(body)), (200, {"visits": 42, "server": "i-abc"}))

    def test_health_does_not_read_the_table(self):
        # A table problem must not get every server replaced.
        self.assertEqual(stats.respond("/health", broken, "i-abc")[0], 200)

    def test_stats_says_so_when_the_table_cannot_be_read(self):
        status, body = stats.respond("/stats", broken, "i-abc")
        self.assertEqual((status, json.loads(body)["server"]), (503, "i-abc"))

    def test_anything_else_is_not_found(self):
        self.assertEqual(stats.respond("/", lambda: 1, "i-abc")[0], 404)

    def test_count_comes_from_the_cli_answer(self):
        self.assertEqual(stats.parse_count('{"Item": {"id": {"S": "resume"}, "visits": {"N": "7"}}}'), 7)
