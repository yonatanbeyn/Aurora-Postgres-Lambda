#!/bin/bash
set -e

FUNCTION_NAME="aurora-writer"
REGION="us-east-1"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/lambda-aurora-role"

# --- REPLACE THESE ---
AURORA_SG_ID="sg-0641e1bdc1cfbcf0a"    # Your Aurora cluster's security group ID
# DB credentials will be set manually in Lambda console env config
# ---------------------

# --- Dynamically resolve VPC from Aurora's security group ---
echo "==> Resolving VPC from Aurora security group..."
VPC_ID=$(aws ec2 describe-security-groups \
  --group-ids $AURORA_SG_ID \
  --region $REGION \
  --query 'SecurityGroups[0].VpcId' \
  --output text)

if [ -z "$VPC_ID" ] || [ "$VPC_ID" = "None" ]; then
  echo "ERROR: Could not resolve VPC ID from Aurora SG $AURORA_SG_ID"
  exit 1
fi
echo "    VPC ID: $VPC_ID"

# --- Dynamically resolve private subnets (subnets with no route to IGW) ---
echo "==> Discovering private subnets in VPC $VPC_ID..."

# Get all route table associations: subnet -> route table
ALL_SUBNET_IDS=$(aws ec2 describe-subnets \
  --filters "Name=vpc-id,Values=$VPC_ID" \
  --region $REGION \
  --query 'Subnets[*].SubnetId' \
  --output text)

# Get subnets that have a route to an Internet Gateway (public subnets)
PUBLIC_SUBNETS=$(aws ec2 describe-route-tables \
  --filters "Name=vpc-id,Values=$VPC_ID" \
  --region $REGION \
  --query 'RouteTables[?Routes[?GatewayId!=`null` && starts_with(GatewayId, `igw-`)]].Associations[*].SubnetId' \
  --output text)

# Build comma-separated list of private subnet IDs
SUBNET_IDS=""
for subnet in $ALL_SUBNET_IDS; do
  if ! echo "$PUBLIC_SUBNETS" | grep -qw "$subnet"; then
    SUBNET_IDS="${SUBNET_IDS:+$SUBNET_IDS,}$subnet"
  fi
done

if [ -z "$SUBNET_IDS" ]; then
  echo "ERROR: No private subnets found in VPC $VPC_ID"
  exit 1
fi
echo "    Private subnets: $SUBNET_IDS"

# --- Create Lambda security group (idempotent) ---
echo "==> Creating Lambda security group..."
EXISTING_LAMBDA_SG=$(aws ec2 describe-security-groups \
  --filters "Name=group-name,Values=lambda-aurora-sg" "Name=vpc-id,Values=$VPC_ID" \
  --region $REGION \
  --query 'SecurityGroups[0].GroupId' \
  --output text 2>/dev/null || true)

if [ -z "$EXISTING_LAMBDA_SG" ] || [ "$EXISTING_LAMBDA_SG" = "None" ]; then
  LAMBDA_SG_ID=$(aws ec2 create-security-group \
    --group-name lambda-aurora-sg \
    --description "SG for Lambda to Aurora access" \
    --vpc-id $VPC_ID \
    --region $REGION \
    --query 'GroupId' \
    --output text)
  echo "    Created Lambda SG: $LAMBDA_SG_ID"
else
  LAMBDA_SG_ID=$EXISTING_LAMBDA_SG
  echo "    Reusing existing Lambda SG: $LAMBDA_SG_ID"
fi

# --- Authorize Lambda SG as source on Aurora's SG (idempotent) ---
echo "==> Authorizing Lambda SG ingress on Aurora SG..."
RULE_EXISTS=$(aws ec2 describe-security-groups \
  --group-ids $AURORA_SG_ID \
  --region $REGION \
  --query "SecurityGroups[0].IpPermissions[?FromPort==\`5432\` && UserIdGroupPairs[?GroupId=='$LAMBDA_SG_ID']]" \
  --output text)

if [ -z "$RULE_EXISTS" ]; then
  aws ec2 authorize-security-group-ingress \
    --group-id $AURORA_SG_ID \
    --protocol tcp \
    --port 5432 \
    --source-group $LAMBDA_SG_ID \
    --region $REGION
  echo "    Ingress rule added to Aurora SG."
else
  echo "    Ingress rule already exists, skipping."
fi

# --- Create IAM role (idempotent) ---
echo "==> Setting up IAM role..."
ROLE_EXISTS=$(aws iam get-role \
  --role-name lambda-aurora-role \
  --query 'Role.Arn' \
  --output text 2>/dev/null || true)

if [ -z "$ROLE_EXISTS" ] || [ "$ROLE_EXISTS" = "None" ]; then
  echo "    Creating IAM role lambda-aurora-role..."
  aws iam create-role \
    --role-name lambda-aurora-role \
    --assume-role-policy-document '{
      "Version": "2012-10-17",
      "Statement": [{
        "Effect": "Allow",
        "Principal": { "Service": "lambda.amazonaws.com" },
        "Action": "sts:AssumeRole"
      }]
    }' > /dev/null

  echo "    Attaching VPC execution policy..."
  aws iam attach-role-policy \
    --role-name lambda-aurora-role \
    --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole

  echo "    Attaching CloudWatch Logs policy..."
  aws iam attach-role-policy \
    --role-name lambda-aurora-role \
    --policy-arn arn:aws:iam::aws:policy/CloudWatchLogsFullAccess

  echo "    Waiting for role to propagate..."
  aws iam wait role-exists --role-name lambda-aurora-role
  sleep 10  # IAM propagation delay before Lambda can use it
  echo "    IAM role created: $ROLE_ARN"
else
  echo "    Reusing existing IAM role: $ROLE_EXISTS"
  ROLE_ARN=$ROLE_EXISTS
fi

echo "==> Building dependencies for Amazon Linux (via Docker)..."
rm -rf package/
mkdir -p package
docker run --rm \
  --platform linux/amd64 \
  -v "$PWD/requirements.txt":/requirements.txt \
  -v "$PWD/package":/package \
  python:3.12-slim \
  pip install -r /requirements.txt -t /package --quiet

echo "==> Copying function code..."
cp lambda_function.py package/

echo "==> Zipping package..."
cd package
zip -r9 ../function.zip . -x "*.pyc" "__pycache__/*"
cd ..

echo "==> Checking if function exists..."
FUNCTION_EXISTS=$(aws lambda get-function \
  --function-name $FUNCTION_NAME \
  --region $REGION 2>&1 || true)

if echo "$FUNCTION_EXISTS" | grep -q "ResourceNotFoundException"; then
  echo "==> Creating Lambda function in your VPC..."
  aws lambda create-function \
    --function-name $FUNCTION_NAME \
    --runtime python3.12 \
    --role $ROLE_ARN \
    --handler lambda_function.lambda_handler \
    --zip-file fileb://function.zip \
    --timeout 30 \
    --memory-size 256 \
    --region $REGION \
    --vpc-config SubnetIds=$SUBNET_IDS,SecurityGroupIds=$LAMBDA_SG_ID
  echo "==> Function created!"
else
  echo "==> Updating existing Lambda function code..."
  aws lambda update-function-code \
    --function-name $FUNCTION_NAME \
    --zip-file fileb://function.zip \
    --region $REGION

  echo "==> Waiting for code update to complete..."
  aws lambda wait function-updated \
    --function-name $FUNCTION_NAME \
    --region $REGION

  echo "==> Updating function configuration..."
  aws lambda update-function-configuration \
    --function-name $FUNCTION_NAME \
    --region $REGION \
    --vpc-config SubnetIds=$SUBNET_IDS,SecurityGroupIds=$LAMBDA_SG_ID
  echo "==> Function updated!"
fi

echo "==> Cleaning up..."
rm -rf package/ function.zip

echo "==> Waiting for function to be active..."
aws lambda wait function-active \
  --function-name $FUNCTION_NAME \
  --region $REGION

echo "==> Done! Testing invocation..."
aws lambda invoke \
  --function-name $FUNCTION_NAME \
  --payload '{"test": "hello aurora"}' \
  --region $REGION \
  --cli-binary-format raw-in-base64-out \
  response.json

cat response.json
