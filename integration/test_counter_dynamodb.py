"""The real function against DynamoDB Local, with the table keyed as app/main.tf declares it.

Run by the pull request workflow. It needs AWS_ENDPOINT_URL_DYNAMODB (which boto3 reads itself) and dummy
credentials. It does not check permissions, memory or time limits: staging does.
"""

import json
import os
import re
import sys
import unittest
import uuid
from pathlib import Path

import boto3

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "function"))
import counter  # noqa: E402


def declared_key():
    """The key name and type of the visits table, from the Terraform that creates the real one."""
    source = (ROOT / "app" / "main.tf").read_text()
    table = re.search(r'resource "aws_dynamodb_table" "visits" \{.*?\n\}', source, re.S).group(0)
    name = re.search(r'hash_key\s*=\s*"([^"]+)"', table).group(1)
    kind = re.search(r'attribute \{\s*name\s*=\s*"' + name + r'"\s*type\s*=\s*"([SNB])"', table).group(1)
    return name, kind


class CounterAgainstDynamoDBTest(unittest.TestCase):
    def setUp(self):
        os.environ["AWS_ENDPOINT_URL_DYNAMODB"]  # fail here rather than reach the real service
        os.environ["BUILD_ID"] = "local"
        os.environ["TABLE_NAME"] = f"visits-{uuid.uuid4().hex}"
        name, kind = declared_key()
        table = boto3.resource("dynamodb").create_table(
            TableName=os.environ["TABLE_NAME"],
            KeySchema=[{"AttributeName": name, "KeyType": "HASH"}],
            AttributeDefinitions=[{"AttributeName": name, "AttributeType": kind}],
            BillingMode="PAY_PER_REQUEST",
        )
        table.wait_until_exists()
        self.addCleanup(table.delete)
        counter.get_table.cache_clear()

    def test_two_visits_count_up(self):
        counts = [json.loads(counter.handler({}, None)["body"])["count"] for _ in range(2)]
        self.assertEqual(counts, [1, 2])


if __name__ == "__main__":
    unittest.main()
