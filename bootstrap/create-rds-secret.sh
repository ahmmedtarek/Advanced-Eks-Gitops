#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../Advanced-Eks-Platform/Terraform/environment/dev"   # adjust to where your repos live

SECRET_ARN=$(terraform output -raw db_secret_arn)
SECRET_JSON=$(aws secretsmanager get-secret-value --secret-id "$SECRET_ARN" \
  --region eu-north-1 --query SecretString --output text)

kubectl create secret generic rds-secret -n app \
  --from-literal=POSTGRES_DB=postgres \
  --from-literal=POSTGRES_USER="$(echo "$SECRET_JSON" | jq -r .username)" \
  --from-literal=POSTGRES_PASSWORD="$(echo "$SECRET_JSON" | jq -r .password)" \
  --dry-run=client -o yaml | kubectl apply -f -
