import json
import boto3
import os
from datetime import datetime

firehose = boto3.client("firehose")
STREAM_NAME = os.environ.get("FIREHOSE_STREAM_NAME")


def lambda_handler(event, context):
    """
    API Gateway (HTTP API, payload v2) → Lambda → Firehose の流れを実装
    /test    → Hello from iPhone API を返す
    /sensor  → JSON を Firehose に PutRecord
    """

    print("Event:", json.dumps(event))  # デバッグ用

    # どのパスに来たか判定（/test /sensor）
    path = event.get("rawPath", "")

    # -----------------------------
    # ① /test → Hello API を返す
    # -----------------------------
    if path == "/test":
        return {
            "statusCode": 200,
            "headers": {"Content-Type": "application/json"},
            "body": json.dumps({"message": "Hello from iPhone API"})
        }

    # -----------------------------
    # ② /sensor → Firehose に送信
    # -----------------------------
    try:
        body = event.get("body")
        if body is None:
            return {
                "statusCode": 400,
                "body": json.dumps({"error": "Missing body"})
            }

        # JSON パース
        data = json.loads(body)

        # timestamp が無ければ自動付与
        if "timestamp" not in data:
            data["timestamp"] = datetime.utcnow().isoformat() + "Z"

        # Firehose へ PutRecord
        response = firehose.put_record(
            DeliveryStreamName=STREAM_NAME,
            Record={
                "Data": (json.dumps(data) + "\n").encode("utf-8")
            }
        )

        return {
            "statusCode": 200,
            "body": json.dumps({
                "message": "success",
                "firehose_response": response
            })
        }

    except Exception as e:
        print("Error:", str(e))
        return {
            "statusCode": 500,
            "body": json.dumps({"error": str(e)})
        }
