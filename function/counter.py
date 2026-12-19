"""Visitor counter: add one to the stored number and return it, with the build that answered.

A request with the header "x-probe: 1" (release traffic, the hourly check) adds nothing.
"""

import functools
import json
import os
import random
import time


@functools.lru_cache(maxsize=None)  # building the client is slow; keep it while the sandbox lives
def get_table():
    import boto3  # part of the Lambda runtime; imported here so the tests need no AWS library

    return boto3.resource("dynamodb").Table(os.environ["TABLE_NAME"])


def handler(event, context):
    build = os.environ["BUILD_ID"]
    started = time.perf_counter()
    probe = (event.get("headers") or {}).get("x-probe") == "1"  # API Gateway lowercases header names
    # DELIBERATE BREAK, to prove the rollback: one request in five fails, only inside Lambda, so the tests pass.
    if "AWS_LAMBDA_FUNCTION_NAME" in os.environ and random.random() < 0.2:
        raise RuntimeError("deliberate failure, one in five")
    result = get_table().update_item(
        Key={"id": "resume"},
        UpdateExpression="ADD visits :n",
        ExpressionAttributeValues={":n": 0 if probe else 1},
        ReturnValues="UPDATED_NEW",
    )
    ms = round((time.perf_counter() - started) * 1000, 1)
    print(json.dumps({"build": build, "probe": probe, "ms": ms}))  # searched with Logs Insights
    return {
        "statusCode": 200,
        "headers": {"content-type": "application/json", "cache-control": "no-store"},
        "body": json.dumps({"count": int(result["Attributes"]["visits"]), "build": build}),
    }
