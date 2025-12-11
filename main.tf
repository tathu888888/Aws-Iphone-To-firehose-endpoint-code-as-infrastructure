############################################################
# Terraform & Provider 設定
############################################################

terraform {
  required_version = ">= 1.3.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
}

provider "aws" {
  region = "ap-northeast-1"
}

############################################################
# ローカル変数
############################################################

locals {
  project_name = "iphone-sensor-dwh"

  common_tags = {
    Project = local.project_name
  }
}

############################################################
# 共通: アカウント情報
############################################################

data "aws_caller_identity" "current" {}

############################################################
# S3 バケット（データレイク）
############################################################

resource "aws_s3_bucket" "datalake" {
  bucket = "${local.project_name}-datalake"

  tags = local.common_tags
}

resource "aws_s3_bucket_public_access_block" "datalake_public_block" {
  bucket = aws_s3_bucket.datalake.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# raw データ格納プレフィックス（フォルダっぽいもの）
resource "aws_s3_object" "raw_prefix" {
  bucket  = aws_s3_bucket.datalake.bucket
  key     = "raw/"
  content = ""
}

############################################################
# Kinesis Firehose (Lambda → Firehose → S3)
############################################################

# Firehose 用 IAM ロール
resource "aws_iam_role" "firehose_role" {
  name = "${local.project_name}-firehose-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Action = "sts:AssumeRole",
      Effect = "Allow",
      Principal = {
        Service = "firehose.amazonaws.com"
      }
    }]
  })

  tags = local.common_tags
}

# Firehose が S3 に書き込むためのポリシー
data "aws_iam_policy_document" "firehose_s3_policy" {
  statement {
    actions = [
      "s3:AbortMultipartUpload",
      "s3:GetBucketLocation",
      "s3:GetObject",
      "s3:ListBucket",
      "s3:ListBucketMultipartUploads",
      "s3:PutObject"
    ]

    resources = [
      aws_s3_bucket.datalake.arn,
      "${aws_s3_bucket.datalake.arn}/*"
    ]
  }
}

resource "aws_iam_policy" "firehose_s3_policy" {
  name   = "${local.project_name}-firehose-s3-policy"
  policy = data.aws_iam_policy_document.firehose_s3_policy.json
}

resource "aws_iam_role_policy_attachment" "firehose_s3_attach" {
  role       = aws_iam_role.firehose_role.name
  policy_arn = aws_iam_policy.firehose_s3_policy.arn
}

# Firehose デリバリーストリーム
resource "aws_kinesis_firehose_delivery_stream" "sensor_stream" {
  name        = "${local.project_name}-stream"
  destination = "extended_s3"

  extended_s3_configuration {
    role_arn   = aws_iam_role.firehose_role.arn
    bucket_arn = aws_s3_bucket.datalake.arn
    prefix     = "raw/"

    buffering_size     = 5
    buffering_interval = 300

    compression_format = "GZIP"
  }

  tags = local.common_tags
}
############################################################
# Lambda (API → Lambda → Firehose)
############################################################

# Lambda 実行ロール
resource "aws_iam_role" "lambda_exec" {
  name = "${local.project_name}-lambda-exec-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17",
    Statement = [{
      Action = "sts:AssumeRole",
      Effect = "Allow",
      Principal = {
        Service = "lambda.amazonaws.com"
      }
    }]
  })

  tags = local.common_tags
}

# Lambda が Firehose + CloudWatch Logs を使うためのポリシー
data "aws_iam_policy_document" "lambda_firehose_logs_policy" {
  # Firehose への書き込み
  statement {
    sid = "AllowWriteToFirehose"
    actions = [
      "firehose:PutRecord",
      "firehose:PutRecordBatch"
    ]
    resources = [
      "arn:aws:firehose:ap-northeast-1:${data.aws_caller_identity.current.account_id}:deliverystream/${local.project_name}-stream"
    ]
  }

  # CloudWatch Logs
  statement {
    sid = "AllowLogs"
    actions = [
      "logs:CreateLogGroup",
      "logs:CreateLogStream",
      "logs:PutLogEvents"
    ]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "lambda_firehose_logs_policy" {
  name   = "${local.project_name}-lambda-firehose-logs-policy"
  policy = data.aws_iam_policy_document.lambda_firehose_logs_policy.json
}

resource "aws_iam_role_policy_attachment" "lambda_firehose_logs_attach" {
  role       = aws_iam_role.lambda_exec.name
  policy_arn = aws_iam_policy.lambda_firehose_logs_policy.arn
}

# Lambda 関数
# ※ 同じフォルダに lambda.zip (中に app.py, handler: app.lambda_handler) を置いておくこと
resource "aws_lambda_function" "api_handler" {
  function_name = "${local.project_name}-api-handler"

  handler = "app.lambda_handler"
  runtime = "python3.11"
  role    = aws_iam_role.lambda_exec.arn

  filename         = "lambda.zip"
  source_code_hash = filebase64sha256("lambda.zip")

  timeout = 10

  environment {
    variables = {
      FIREHOSE_STREAM_NAME = aws_kinesis_firehose_delivery_stream.sensor_stream.name
    }
  }

  tags = local.common_tags
}

############################################################
# API Gateway HTTP API (iPhone から叩くエンドポイント)
############################################################

resource "aws_apigatewayv2_api" "http_api" {
  name          = "${local.project_name}-http-api"
  protocol_type = "HTTP"

  tags = local.common_tags
}

resource "aws_apigatewayv2_integration" "lambda_integration" {
  api_id                 = aws_apigatewayv2_api.http_api.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.api_handler.invoke_arn
  integration_method     = "POST"
  payload_format_version = "2.0"
}

resource "aws_apigatewayv2_route" "sensor_route" {
  api_id    = aws_apigatewayv2_api.http_api.id
  route_key = "POST /sensor"

  target = "integrations/${aws_apigatewayv2_integration.lambda_integration.id}"
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.http_api.id
  name        = "$default"
  auto_deploy = true

  tags = local.common_tags
}

# API Gateway から Lambda を呼び出す許可
resource "aws_lambda_permission" "allow_apigw_invoke" {
  statement_id  = "AllowAPIGatewayInvoke"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.api_handler.arn
  principal     = "apigateway.amazonaws.com"

  source_arn = "${aws_apigatewayv2_api.http_api.execution_arn}/*/*"
}

############################################################
# Output
############################################################

output "api_endpoint" {
  description = "iPhone アプリから叩く HTTP API のエンドポイント URL"
  value       = aws_apigatewayv2_api.http_api.api_endpoint
}

output "s3_datalake_bucket" {
  description = "センサーデータ保存用の S3 バケット名"
  value       = aws_s3_bucket.datalake.bucket
}

output "firehose_stream_name" {
  description = "Firehose デリバリーストリーム名"
  value       = aws_kinesis_firehose_delivery_stream.sensor_stream.name
}


# Glue Catalog Database（DWH 用）
############################################################

resource "aws_glue_catalog_database" "sensor_db" {
  name = "${local.project_name}_db"

  tags = local.common_tags
}


############################################################
# Athena WorkGroup（SQL クエリの実行環境）
############################################################
resource "aws_glue_catalog_table" "sensor_table" {
  name          = "sensor_raw"
  database_name = aws_glue_catalog_database.sensor_db.name
  table_type    = "EXTERNAL_TABLE"

  storage_descriptor {
    location      = "s3://${aws_s3_bucket.datalake.bucket}/raw/"
    input_format  = "org.apache.hadoop.mapred.TextInputFormat"
    output_format = "org.apache.hadoop.hive.ql.io.IgnoreKeyTextOutputFormat"

    ser_de_info {
      name                  = "json-serde"
      serialization_library = "org.openx.data.jsonserde.JsonSerDe"
    }

    columns {
      name = "device_id"
      type = "string"
    }

    columns {
      name = "sensor_type"
      type = "string"
    }

    columns {
      name = "value"
      type = "double"
    }

    columns {
      name = "timestamp"
      type = "string"
    }
  }

  parameters = {
    classification = "json"
  }
}
