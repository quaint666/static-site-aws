import json
import os
import sys
import unittest
from decimal import Decimal
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "function"))
import counter  # noqa: E402


class FakeTable:
    """Stands in for the DynamoDB table: one atomic ADD per call."""

    def __init__(self):
        self.visits = 0
        self.calls = []

    def update_item(self, **kwargs):
        self.calls.append(kwargs)
        self.visits += int(kwargs["ExpressionAttributeValues"][":n"])
        return {"Attributes": {"visits": Decimal(self.visits)}}


class HandlerTest(unittest.TestCase):
    def setUp(self):
        self.table = FakeTable()
        env = mock.patch.dict(os.environ, {"BUILD_ID": "abc123"})
        env.start()
        self.addCleanup(env.stop)
        table = mock.patch.object(counter, "get_table", return_value=self.table)
        table.start()
        self.addCleanup(table.stop)

    def call(self, event=None):
        with mock.patch("builtins.print") as printed:
            response = counter.handler(event or {}, None)
        self.logged = [json.loads(c.args[0]) for c in printed.call_args_list]
        return response["statusCode"], json.loads(response["body"])

    def test_counts_each_visit(self):
        self.assertEqual(self.call(), (200, {"count": 1, "build": "abc123"}))
        self.assertEqual(self.call(), (200, {"count": 2, "build": "abc123"}))

    def test_increment_is_atomic(self):
        self.call()
        self.assertEqual(self.table.calls[0]["UpdateExpression"], "ADD visits :n")

    def test_a_probe_reads_the_count_without_adding_to_it(self):
        self.call()
        probe = {"headers": {"x-probe": "1"}}
        self.assertEqual(self.call(probe), (200, {"count": 1, "build": "abc123"}))
        self.assertEqual(self.call(probe), (200, {"count": 1, "build": "abc123"}))

    def test_only_the_probe_header_stops_the_count(self):
        for event in ({"headers": None}, {"headers": {"x-probe": "0"}}, {"headers": {"accept": "*/*"}}):
            self.call(event)
        self.assertEqual(self.table.visits, 3)

    def test_each_request_logs_one_line(self):
        self.call({"headers": {"x-probe": "1"}})
        (line,) = self.logged
        self.assertEqual((line["build"], line["probe"]), ("abc123", True))
        self.assertIsInstance(line["ms"], float)

    def test_missing_build_id_fails_loudly(self):
        del os.environ["BUILD_ID"]
        with self.assertRaises(KeyError):
            counter.handler({}, None)


class TableTest(unittest.TestCase):
    def test_client_is_made_once_per_sandbox(self):
        boto3 = mock.MagicMock()
        counter.get_table.cache_clear()
        self.addCleanup(counter.get_table.cache_clear)
        with mock.patch.dict(sys.modules, {"boto3": boto3}), mock.patch.dict(os.environ, {"TABLE_NAME": "t"}):
            counter.get_table()
            counter.get_table()
        boto3.resource.assert_called_once_with("dynamodb")


if __name__ == "__main__":
    unittest.main()
