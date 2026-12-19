"""Visitor counter: add one to the stored number and return it, with the build that answered."""

import functools
import json
import os


@functools.lru_cache(maxsize=None)  # building the client is slow; keep it while the sandbox lives
def get_table():
    import boto3  # part of the Lambda runtime; imported here so the tests need no AWS library

    return boto3.resource("dynamodb").Table(os.environ["TABLE_NAME"])


def handler(event, context):
    build = os.environ["BUILD_ID"]
    result = get_table().update_item(
        Key={"pk": "resume"},
        UpdateExpression="ADD visits :one",
        ExpressionAttributeValues={":one": 1},
        ReturnValues="UPDATED_NEW",
    )
    return {
        "statusCode": 200,
        "headers": {"content-type": "application/json", "cache-control": "no-store"},
        "body": json.dumps({"count": int(result["Attributes"]["visits"]), "build": build}),
    }
