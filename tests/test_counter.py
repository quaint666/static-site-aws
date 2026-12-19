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
        self.visits += 1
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

    def call(self):
        response = counter.handler({}, None)
        return response["statusCode"], json.loads(response["body"])

    def test_counts_each_visit(self):
        self.assertEqual(self.call(), (200, {"count": 1, "build": "abc123"}))
        self.assertEqual(self.call(), (200, {"count": 2, "build": "abc123"}))

    def test_increment_is_atomic(self):
        self.call()
        self.assertEqual(self.table.calls[0]["UpdateExpression"], "ADD visits :one")

    def test_missing_build_id_fails_loudly(self):
        del os.environ["BUILD_ID"]
        with self.assertRaises(KeyError):
            counter.handler({}, None)


if __name__ == "__main__":
    unittest.main()
