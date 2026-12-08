#!/usr/bin/env bash
#
# deploy-retail-store.sh - ONE idempotent script to create the entire stack:
#   - installs tooling (aws cli v2, docker, kubectl, jq, git, envsubst)
#   - VPC + networking, EKS cluster, managed node group
#   - backing datastores: RDS MySQL, RDS PostgreSQL, ElastiCache Redis,
#     Amazon MQ (RabbitMQ), DynamoDB  + connection secrets
#   - clones the app repo, builds each service image, pushes to ECR
#   - renders k8s manifests and deploys the application
#
# Every step checks for existing resources first, so re-running converges
# instead of erroring or duplicating. State is tracked in eks-state.env.
#
# Usage:
#   ./deploy-retail-store.sh deploy     # create / converge EVERYTHING
#   ./deploy-retail-store.sh cleanup    # tear everything down
#
set -euo pipefail

# =====================================================================
# Configuration - edit these to suit your environment
# =====================================================================
export AWS_REGION="${AWS_REGION:-us-east-1}"
export CLUSTER_NAME="${CLUSTER_NAME:-scaler-eks-cluster}"
export K8S_VERSION="${K8S_VERSION:-1.33}"

# IAM
export CLUSTER_ROLE_NAME="ScalerEKSClusterRole"
export NODE_ROLE_NAME="ScalerEKSNodeRole"
export INSTANCE_PROFILE_NAME="ScalerEKSNodeInstanceProfile"

# Networking
export VPC_CIDR="10.0.0.0/16"
export PUBLIC_SUBNET_1_CIDR="10.0.1.0/24"
export PUBLIC_SUBNET_2_CIDR="10.0.2.0/24"
export AZ_1="${AWS_REGION}a"
export AZ_2="${AWS_REGION}b"

# Worker nodes
export NODE_INSTANCE_TYPE="t3.medium"
export NODE_SG_NAME="ScalerEKSNodeSG"
export KEY_NAME="ScalerEKSKey"
export KEY_FILE="ScalerEKSKey.pem"

# Application
export APP_NAMESPACE="retail-store"
export ECR_SERVICES="ui catalog cart checkout orders"
export SERVICES="${SERVICES:-$ECR_SERVICES}"
export IMAGE_TAG="${IMAGE_TAG:-latest}"

# Application source repo (cloned automatically)
export REPO_URL="${REPO_URL:-https://github.com/vilasvarghesescaler/retail-store-shop-demo.git}"
export REPO_DIR="${REPO_DIR:-retail-store-shop-demo}"

# Tool-download arch (for aws cli). TARGET_PLATFORM is the IMAGE arch and must
# match the node group (AL2023_x86_64_STANDARD -> linux/amd64).
case "$(uname -m)" in
  x86_64|amd64)  AWS_ARCH=x86_64 ;;
  aarch64|arm64) AWS_ARCH=aarch64 ;;
  *) echo "Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac
export AWS_ARCH
export BUILD_PLATFORM="${TARGET_PLATFORM:-linux/amd64}"

# ---- Backing datastores (lowest-cost / single-AZ sizing) ----
# catalog -> RDS MySQL ; orders -> RDS PostgreSQL + Amazon MQ (RabbitMQ)
# carts   -> DynamoDB   ; checkout -> ElastiCache Redis
export DB_SUBNET_GROUP="${CLUSTER_NAME}-db-subnets"
export DATASTORE_SG_NAME="${CLUSTER_NAME}-datastore-sg"

# RDS MySQL (catalog)
export CATALOG_DB_ID="${CLUSTER_NAME}-catalog-mysql"
export CATALOG_DB_CLASS="db.t3.micro"
export CATALOG_DB_NAME="catalog"
export CATALOG_DB_USER="catalog"

# RDS PostgreSQL (orders)
export ORDERS_DB_ID="${CLUSTER_NAME}-orders-pg"
export ORDERS_DB_CLASS="db.t3.micro"
export ORDERS_DB_NAME="orders"
export ORDERS_DB_USER="orders"

# ElastiCache Redis (checkout)
export CHECKOUT_REDIS_ID="${CLUSTER_NAME}-checkout-redis"
export CHECKOUT_REDIS_NODE_TYPE="cache.t3.micro"

# Amazon MQ RabbitMQ (orders messaging)
# NOTE: RabbitMQ does NOT support mq.t3.micro for new brokers in most regions.
# This default is a safe floor; the script auto-detects the smallest type AWS
# actually offers for RabbitMQ in your region and overrides this at runtime.
export ORDERS_MQ_NAME="${CLUSTER_NAME}-orders-mq"
export ORDERS_MQ_INSTANCE_TYPE="${ORDERS_MQ_INSTANCE_TYPE:-mq.m5.large}"
export ORDERS_MQ_USER="orders"

# DynamoDB (carts)
export CARTS_DDB_TABLE="${CLUSTER_NAME}-carts"

# ---- Bedrock EKS log analyzer (optional add-on) ----
export ENABLE_LOG_ANALYZER="${ENABLE_LOG_ANALYZER:-true}"
export ANALYZER_REPO_URL="${ANALYZER_REPO_URL:-https://github.com/Raj-pro/eks_log_analyzer_through_bedrock.git}"
export ANALYZER_DIR="${ANALYZER_DIR:-eks_log_analyzer_through_bedrock}"
# Bedrock model. Claude 3.x is retired/legacy on Bedrock; default to a current
# active model. The script also auto-detects the newest active Anthropic model
# at runtime and uses that if found, overriding this default.
export BEDROCK_MODEL_ID="${BEDROCK_MODEL_ID:-global.anthropic.claude-sonnet-4-6}"
# EKS control-plane log types to enable in CloudWatch
export EKS_LOG_TYPES="${EKS_LOG_TYPES:-api,audit,authenticator,controllerManager,scheduler}"

export AWS_DEFAULT_REGION="$AWS_REGION"

# File used to persist generated resource IDs between deploy/cleanup runs
STATE_FILE="${STATE_FILE:-./eks-state.env}"

# =====================================================================
# Helpers
# =====================================================================
log()  { echo -e "\n\033[1;34m==>\033[0m $*"; }
warn() { echo -e "\033[1;33m[warn]\033[0m $*" >&2; }
die()  { echo -e "\033[1;31m[error]\033[0m $*" >&2; exit 1; }
sub()  { echo -e "\033[1;34m==>\033[0m $*"; }

require_tools() {
  for t in aws kubectl jq envsubst; do
    command -v "$t" >/dev/null 2>&1 || die "Required tool '$t' not found in PATH."
  done
  aws sts get-caller-identity >/dev/null 2>&1 || die "AWS CLI is not configured or credentials are invalid."
}

# Persist a key=value to the state file, replacing any prior entry for that key
save_state() {
  touch "$STATE_FILE"
  grep -v "^export $1=" "$STATE_FILE" > "${STATE_FILE}.tmp" 2>/dev/null || true
  mv "${STATE_FILE}.tmp" "$STATE_FILE"
  echo "export $1=\"$2\"" >> "$STATE_FILE"
}
load_state() { [[ -f "$STATE_FILE" ]] && source "$STATE_FILE" || true; }

# Look up a VPC by Name tag; echoes the ID or nothing
find_vpc_by_name() {
  aws ec2 describe-vpcs --filters "Name=tag:Name,Values=$1" \
    --query "Vpcs[0].VpcId" --output text 2>/dev/null | grep -v '^None$' || true
}
# Look up a subnet by Name tag
find_subnet_by_name() {
  aws ec2 describe-subnets --filters "Name=tag:Name,Values=$1" \
    --query "Subnets[0].SubnetId" --output text 2>/dev/null | grep -v '^None$' || true
}
# Look up an internet gateway by Name tag
find_igw_by_name() {
  aws ec2 describe-internet-gateways --filters "Name=tag:Name,Values=$1" \
    --query "InternetGateways[0].InternetGatewayId" --output text 2>/dev/null | grep -v '^None$' || true
}
# Look up a route table by Name tag
find_rtb_by_name() {
  aws ec2 describe-route-tables --filters "Name=tag:Name,Values=$1" \
    --query "RouteTables[0].RouteTableId" --output text 2>/dev/null | grep -v '^None$' || true
}
# Look up a security group by name within a VPC
find_sg_by_name() {
  aws ec2 describe-security-groups \
    --filters "Name=group-name,Values=$1" "Name=vpc-id,Values=$2" \
    --query "SecurityGroups[0].GroupId" --output text 2>/dev/null | grep -v '^None$' || true
}

# Generate a random alphanumeric password (RDS/MQ reject many special chars)
gen_password() { LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 20; echo; }

# Fetch-or-create a password, persisting it in state so re-runs reuse it
ensure_password() {  # $1 = state var name
  local var="$1"
  if [[ -z "${!var:-}" ]]; then
    local pw; pw="$(gen_password)"
    save_state "$var" "$pw"
    export "$var=$pw"
  fi
}

# Run a command but don't abort the whole script if it fails (used in cleanup)
try() { "$@" 2>/dev/null || warn "command failed (continuing): $*"; }

# =====================================================================
# Deploy
# =====================================================================
deploy() {
  install_prereqs
  require_tools
  load_state   # reuse any resources from a prior (possibly partial) run
  save_state AWS_REGION "$AWS_REGION"
  save_state CLUSTER_NAME "$CLUSTER_NAME"

  export ACCOUNT_ID=$(aws sts get-caller-identity --query "Account" --output text)
  log "Deploying into account $ACCOUNT_ID, region $AWS_REGION"

  # ---- IAM roles ----
  log "Creating IAM roles"
  if ! aws iam get-role --role-name "$CLUSTER_ROLE_NAME" >/dev/null 2>&1; then
    aws iam create-role --role-name "$CLUSTER_ROLE_NAME" \
      --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"eks.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
  fi
  aws iam attach-role-policy --role-name "$CLUSTER_ROLE_NAME" \
    --policy-arn arn:aws:iam::aws:policy/AmazonEKSClusterPolicy

  if ! aws iam get-role --role-name "$NODE_ROLE_NAME" >/dev/null 2>&1; then
    aws iam create-role --role-name "$NODE_ROLE_NAME" \
      --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
  fi
  for POLICY in AmazonEKSWorkerNodePolicy AmazonEKS_CNI_Policy AmazonEC2ContainerRegistryReadOnly; do
    aws iam attach-role-policy --role-name "$NODE_ROLE_NAME" \
      --policy-arn "arn:aws:iam::aws:policy/${POLICY}"
  done

  export CLUSTER_ROLE_ARN=$(aws iam get-role --role-name "$CLUSTER_ROLE_NAME" --query "Role.Arn" --output text)
  export NODE_ROLE_ARN=$(aws iam get-role --role-name "$NODE_ROLE_NAME" --query "Role.Arn" --output text)

  # ---- VPC + networking ----
  log "Creating VPC and networking"
  export VPC_ID="${VPC_ID:-$(find_vpc_by_name "${CLUSTER_NAME}-vpc")}"
  if [[ -z "$VPC_ID" ]]; then
    VPC_ID=$(aws ec2 create-vpc --cidr-block "$VPC_CIDR" \
      --tag-specifications "ResourceType=vpc,Tags=[{Key=Name,Value=${CLUSTER_NAME}-vpc}]" \
      --query "Vpc.VpcId" --output text)
  fi
  save_state VPC_ID "$VPC_ID"
  aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-support '{"Value":true}'
  aws ec2 modify-vpc-attribute --vpc-id "$VPC_ID" --enable-dns-hostnames '{"Value":true}'

  export PUBLIC_SUBNET_1="${PUBLIC_SUBNET_1:-$(find_subnet_by_name "${CLUSTER_NAME}-public-1")}"
  if [[ -z "$PUBLIC_SUBNET_1" ]]; then
    PUBLIC_SUBNET_1=$(aws ec2 create-subnet --vpc-id "$VPC_ID" \
      --cidr-block "$PUBLIC_SUBNET_1_CIDR" --availability-zone "$AZ_1" \
      --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=${CLUSTER_NAME}-public-1}]" \
      --query "Subnet.SubnetId" --output text)
  fi
  save_state PUBLIC_SUBNET_1 "$PUBLIC_SUBNET_1"

  export PUBLIC_SUBNET_2="${PUBLIC_SUBNET_2:-$(find_subnet_by_name "${CLUSTER_NAME}-public-2")}"
  if [[ -z "$PUBLIC_SUBNET_2" ]]; then
    PUBLIC_SUBNET_2=$(aws ec2 create-subnet --vpc-id "$VPC_ID" \
      --cidr-block "$PUBLIC_SUBNET_2_CIDR" --availability-zone "$AZ_2" \
      --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=${CLUSTER_NAME}-public-2}]" \
      --query "Subnet.SubnetId" --output text)
  fi
  save_state PUBLIC_SUBNET_2 "$PUBLIC_SUBNET_2"

  aws ec2 modify-subnet-attribute --subnet-id "$PUBLIC_SUBNET_1" --map-public-ip-on-launch
  aws ec2 modify-subnet-attribute --subnet-id "$PUBLIC_SUBNET_2" --map-public-ip-on-launch

  export IGW_ID="${IGW_ID:-$(find_igw_by_name "${CLUSTER_NAME}-igw")}"
  if [[ -z "$IGW_ID" ]]; then
    IGW_ID=$(aws ec2 create-internet-gateway \
      --tag-specifications "ResourceType=internet-gateway,Tags=[{Key=Name,Value=${CLUSTER_NAME}-igw}]" \
      --query "InternetGateway.InternetGatewayId" --output text)
  fi
  save_state IGW_ID "$IGW_ID"
  # Attach only if not already attached to this VPC
  if ! aws ec2 describe-internet-gateways --internet-gateway-ids "$IGW_ID" \
       --query "InternetGateways[0].Attachments[?VpcId=='${VPC_ID}']" --output text 2>/dev/null | grep -q .; then
    aws ec2 attach-internet-gateway --internet-gateway-id "$IGW_ID" --vpc-id "$VPC_ID"
  fi

  export ROUTE_TABLE_ID="${ROUTE_TABLE_ID:-$(find_rtb_by_name "${CLUSTER_NAME}-rt")}"
  if [[ -z "$ROUTE_TABLE_ID" ]]; then
    ROUTE_TABLE_ID=$(aws ec2 create-route-table --vpc-id "$VPC_ID" \
      --tag-specifications "ResourceType=route-table,Tags=[{Key=Name,Value=${CLUSTER_NAME}-rt}]" \
      --query "RouteTable.RouteTableId" --output text)
  fi
  save_state ROUTE_TABLE_ID "$ROUTE_TABLE_ID"
  # create-route fails if the route already exists; treat that as success
  aws ec2 create-route --route-table-id "$ROUTE_TABLE_ID" \
    --destination-cidr-block 0.0.0.0/0 --gateway-id "$IGW_ID" >/dev/null 2>&1 || true
  # associate-route-table fails if already associated; ignore that
  aws ec2 associate-route-table --route-table-id "$ROUTE_TABLE_ID" --subnet-id "$PUBLIC_SUBNET_1" >/dev/null 2>&1 || true
  aws ec2 associate-route-table --route-table-id "$ROUTE_TABLE_ID" --subnet-id "$PUBLIC_SUBNET_2" >/dev/null 2>&1 || true

  # ---- Control plane security group + cluster ----
  log "Creating EKS cluster (this takes 10-15 minutes)"
  export CLUSTER_CONTROL_SG="${CLUSTER_CONTROL_SG:-$(find_sg_by_name "${CLUSTER_NAME}-control-sg" "$VPC_ID")}"
  if [[ -z "$CLUSTER_CONTROL_SG" ]]; then
    CLUSTER_CONTROL_SG=$(aws ec2 create-security-group \
      --group-name "${CLUSTER_NAME}-control-sg" \
      --description "EKS control plane security group" \
      --vpc-id "$VPC_ID" --query "GroupId" --output text)
  fi
  save_state CLUSTER_CONTROL_SG "$CLUSTER_CONTROL_SG"

  # Create the cluster only if it doesn't already exist
  if ! aws eks describe-cluster --name "$CLUSTER_NAME" >/dev/null 2>&1; then
    aws eks create-cluster --name "$CLUSTER_NAME" --role-arn "$CLUSTER_ROLE_ARN" \
      --resources-vpc-config "subnetIds=${PUBLIC_SUBNET_1},${PUBLIC_SUBNET_2},securityGroupIds=${CLUSTER_CONTROL_SG}" \
      --kubernetes-version "$K8S_VERSION" >/dev/null
  else
    log "Cluster $CLUSTER_NAME already exists; reusing it"
  fi
  aws eks wait cluster-active --name "$CLUSTER_NAME"
  aws eks update-kubeconfig --name "$CLUSTER_NAME" --region "$AWS_REGION"
  kubectl get svc

  # ---- Worker nodes (EKS managed node group) ----
  # NOTE: AL2 EKS AMIs were discontinued (Nov 2025); 1.33+ uses AL2023, which
  # bootstraps via nodeadm rather than /etc/eks/bootstrap.sh. A managed node
  # group handles AMI selection, bootstrap, and aws-auth registration for us,
  # so we no longer launch EC2 instances or manage the aws-auth ConfigMap by hand.
  log "Creating managed node group (AL2023)"

  # Optional SSH key for node access. Reconcile AWS-side key with local .pem file.
  if ! aws ec2 describe-key-pairs --key-names "$KEY_NAME" >/dev/null 2>&1; then
    # No key in AWS: create it (overwriting any stale local file)
    aws ec2 create-key-pair --key-name "$KEY_NAME" --query "KeyMaterial" --output text > "$KEY_FILE"
    chmod 400 "$KEY_FILE"
  elif [[ ! -f "$KEY_FILE" ]]; then
    warn "Key pair '$KEY_NAME' exists in AWS but local $KEY_FILE is missing; SSH to nodes won't work unless you have the private key."
  fi

  # Create the node group only if it doesn't already exist
  if ! aws eks describe-nodegroup --cluster-name "$CLUSTER_NAME" \
       --nodegroup-name "${CLUSTER_NAME}-ng" >/dev/null 2>&1; then
    aws eks create-nodegroup \
      --cluster-name "$CLUSTER_NAME" \
      --nodegroup-name "${CLUSTER_NAME}-ng" \
      --node-role "$NODE_ROLE_ARN" \
      --subnets "$PUBLIC_SUBNET_1" "$PUBLIC_SUBNET_2" \
      --instance-types "$NODE_INSTANCE_TYPE" \
      --ami-type AL2023_x86_64_STANDARD \
      --scaling-config minSize=1,maxSize=3,desiredSize=2 \
      --remote-access "ec2SshKey=${KEY_NAME}" >/dev/null
  else
    log "Node group ${CLUSTER_NAME}-ng already exists; reusing it"
  fi
  save_state NODE_GROUP_NAME "${CLUSTER_NAME}-ng"

  log "Waiting for node group to become active (several minutes)..."
  aws eks wait nodegroup-active --cluster-name "$CLUSTER_NAME" --nodegroup-name "${CLUSTER_NAME}-ng"

  kubectl get nodes

  # ---- Backing datastores ----
  provision_datastores

  # ---- Build images + deploy the application ----
  clone_and_build
  deploy_app

  # ---- Optional: Bedrock EKS log analyzer ----
  [[ "$ENABLE_LOG_ANALYZER" == "true" ]] && setup_log_analyzer

  log "Deploy complete. Full stack is up. Resource IDs saved to $STATE_FILE"
}

# =====================================================================
# Tooling install (idempotent; Debian/Ubuntu via apt-get)
# =====================================================================
install_prereqs() {
  log "Ensuring required tooling is installed"
  local need_apt=0
  for t in git jq curl unzip gettext-base; do
    case "$t" in
      gettext-base) command -v envsubst >/dev/null 2>&1 || need_apt=1 ;;
      *) command -v "$t" >/dev/null 2>&1 || need_apt=1 ;;
    esac
  done
  if [[ "$need_apt" == "1" ]]; then
    if command -v apt-get >/dev/null 2>&1; then
      sudo apt-get update -y
      sudo apt-get install -y git jq curl unzip gettext-base
    else
      warn "missing base tools and no apt-get; install git/jq/curl/unzip/envsubst manually"
    fi
  fi

  # AWS CLI v2 (NOT in apt; install from AWS bundle)
  if ! command -v aws >/dev/null 2>&1; then
    sub "installing AWS CLI v2 ($AWS_ARCH)"
    curl -s "https://awscli.amazonaws.com/awscli-exe-linux-${AWS_ARCH}.zip" -o /tmp/awscliv2.zip
    (cd /tmp && unzip -oq awscliv2.zip && sudo ./aws/install --update)
    rm -rf /tmp/aws /tmp/awscliv2.zip
  fi

  # kubectl
  if ! command -v kubectl >/dev/null 2>&1; then
    sub "installing kubectl"
    local kver karch
    kver="$(curl -L -s https://dl.k8s.io/release/stable.txt)"
    karch=amd64; [[ "$AWS_ARCH" == "aarch64" ]] && karch=arm64
    curl -sLO "https://dl.k8s.io/release/${kver}/bin/linux/${karch}/kubectl"
    sudo install -m 0755 kubectl /usr/local/bin/kubectl && rm -f kubectl
  fi

  # Docker
  if ! command -v docker >/dev/null 2>&1; then
    sub "installing Docker"
    curl -fsSL https://get.docker.com | sudo sh
    sudo usermod -aG docker "$USER" || true
    warn "added to 'docker' group; if docker fails with a permission error, run 'newgrp docker' (or re-login) and re-run"
  fi

  command -v aws >/dev/null 2>&1 || die "aws CLI still not available after install"
  aws sts get-caller-identity >/dev/null 2>&1 \
    || die "AWS credentials not configured. Run 'aws configure' or attach an IAM role."
}

# =====================================================================
# Clone the app repo, build each service image, push to ECR
# =====================================================================
clone_and_build() {
  log "Cloning app repo and building images"
  if [[ ! -d "$REPO_DIR/src" ]]; then
    if [[ -d "$REPO_DIR/.git" ]]; then
      git -C "$REPO_DIR" pull --ff-only || true
    else
      sub "cloning $REPO_URL"
      git clone "$REPO_URL" "$REPO_DIR"
    fi
  fi
  [[ -d "$REPO_DIR/src" ]] || die "repo clone failed: no $REPO_DIR/src"

  local REGISTRY="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
  sub "ECR registry: $REGISTRY"
  aws ecr get-login-password --region "$AWS_REGION" \
    | docker login --username AWS --password-stdin "$REGISTRY"

  local SERVICE SRC_DIR REPO LOCAL_IMAGE REMOTE_IMAGE
  for SERVICE in $SERVICES; do
    SRC_DIR="$REPO_DIR/src/$SERVICE"
    [[ -d "$SRC_DIR" ]]            || { warn "no $SRC_DIR; skipping $SERVICE"; continue; }
    [[ -f "$SRC_DIR/Dockerfile" ]] || { warn "no Dockerfile in $SRC_DIR; skipping $SERVICE"; continue; }

    REPO="retail-store/$SERVICE"
    LOCAL_IMAGE="$REPO:$IMAGE_TAG"
    REMOTE_IMAGE="$REGISTRY/$REPO:$IMAGE_TAG"

    aws ecr describe-repositories --repository-names "$REPO" --region "$AWS_REGION" >/dev/null 2>&1 \
      || aws ecr create-repository --repository-name "$REPO" --region "$AWS_REGION" >/dev/null

    sub "building $SERVICE ($BUILD_PLATFORM)"
    docker build --platform "$BUILD_PLATFORM" -t "$LOCAL_IMAGE" "$SRC_DIR"
    docker image inspect "$LOCAL_IMAGE" >/dev/null 2>&1 \
      || die "build did not produce $LOCAL_IMAGE"
    docker tag "$LOCAL_IMAGE" "$REMOTE_IMAGE"
    docker push "$REMOTE_IMAGE"
    sub "pushed $REMOTE_IMAGE"
  done
}

# =====================================================================
# Render k8s manifests and deploy the application
# =====================================================================
deploy_app() {
  log "Deploying application manifests"

  # Resolve the account id directly here so app deploy never depends on an
  # ACCOUNT_ID that got lost between stages (e.g. under sudo or a fresh shell).
  ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
  local REGISTRY="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"

  # Export under every name the manifests might reference, so envsubst fills the
  # image line regardless of which variable the YAML uses.
  export ACCOUNT_ID
  export ACC_ID="$ACCOUNT_ID"
  export AWS_ACCOUNT_ID="$ACCOUNT_ID"
  export ACCOUNT="$ACCOUNT_ID"
  export REGISTRY
  export REGISTRY_URL="$REGISTRY"
  export ECR_REGISTRY="$REGISTRY"
  export REGION="$AWS_REGION"
  export AWS_REGION
  export IMAGE_TAG
  sub "account=$ACCOUNT_ID  registry=$REGISTRY"

  local manifest_dir="$REPO_DIR/k8s-manifests"
  [[ -d "$manifest_dir" ]] || { warn "no $manifest_dir; skipping app deploy"; return 0; }

  kubectl get namespace "$APP_NAMESPACE" >/dev/null 2>&1 \
    || kubectl create namespace "$APP_NAMESPACE"

  local svc f applied=0
  for svc in $SERVICES; do
    f="$manifest_dir/${svc}-deployment.yaml"
    if [[ -f "$f" ]]; then
      sub "applying $svc"
      envsubst < "$f" | kubectl apply -f -
      applied=$((applied+1))
    else
      warn "no manifest for $svc at $f (skipping)"
    fi
  done
  [[ "$applied" -gt 0 ]] || { warn "no manifests applied"; return 0; }

  # Verify the rendered image name; if envsubst still left it malformed (the
  # manifest used a variable we don't know), force the correct image directly
  # with `kubectl set image`, which bypasses the manifest entirely.
  local img
  img=$(kubectl get deploy ui -n "$APP_NAMESPACE" \
        -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
  if [[ -z "$img" || "$img" == .* || "$img" != "${ACCOUNT_ID}".* ]]; then
    warn "rendered image looks wrong ($img); forcing images via 'kubectl set image'"
    for svc in $SERVICES; do
      # container name usually equals the service name; fall back to first container
      local cname
      cname=$(kubectl get deploy "$svc" -n "$APP_NAMESPACE" \
              -o jsonpath='{.spec.template.spec.containers[0].name}' 2>/dev/null || true)
      [[ -z "$cname" ]] && continue
      kubectl set image "deployment/$svc" -n "$APP_NAMESPACE" \
        "${cname}=${REGISTRY}/retail-store/${svc}:${IMAGE_TAG}" >/dev/null 2>&1 \
        && sub "set $svc image -> ${REGISTRY}/retail-store/${svc}:${IMAGE_TAG}" \
        || warn "could not set image for $svc"
    done
  fi

  img=$(kubectl get deploy ui -n "$APP_NAMESPACE" \
        -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)
  sub "ui image now: ${img:-<none>}"
  log "Application deployed. Watch: kubectl get pods -n $APP_NAMESPACE -w"
}

# =====================================================================
# Bedrock EKS log analyzer (optional add-on)
# Enables EKS control-plane logging, grants Bedrock + CloudWatch Logs
# permissions, clones the analyzer, and installs its Python deps.
# =====================================================================
setup_log_analyzer() {
  log "Setting up Bedrock EKS log analyzer"

  # 1. Enable EKS control-plane logging (idempotent: update is a no-op if already on)
  sub "enabling EKS control-plane logging ($EKS_LOG_TYPES)"
  local types_json
  types_json=$(printf '"%s",' ${EKS_LOG_TYPES//,/ }); types_json="[${types_json%,}]"
  aws eks update-cluster-config --name "$CLUSTER_NAME" --region "$AWS_REGION" \
    --logging "{\"clusterLogging\":[{\"types\":${types_json},\"enabled\":true}]}" \
    >/dev/null 2>&1 \
    && sub "logging update requested (takes a few min to appear in CloudWatch)" \
    || sub "logging already enabled (or no change needed)"

  # 2. Grant the running identity Bedrock + Logs read access.
  #    Attaches an inline policy to the role behind the current credentials
  #    (works for an EC2 instance role; harmless if it's already allowed).
  local caller_arn role_name
  caller_arn=$(aws sts get-caller-identity --query Arn --output text 2>/dev/null || true)
  if [[ "$caller_arn" == *":assumed-role/"* ]]; then
    role_name=$(echo "$caller_arn" | sed -E 's#.*:assumed-role/([^/]+)/.*#\1#')
    sub "attaching analyzer permissions to role $role_name"
    aws iam put-role-policy --role-name "$role_name" \
      --policy-name "EKSLogAnalyzerBedrock" \
      --policy-document '{
        "Version":"2012-10-17",
        "Statement":[{
          "Effect":"Allow",
          "Action":["eks:DescribeCluster","eks:ListClusters",
                    "logs:DescribeLogGroups","logs:FilterLogEvents","logs:DescribeLogStreams",
                    "bedrock:InvokeModel"],
          "Resource":"*"
        }]
      }' >/dev/null 2>&1 \
      && sub "permissions attached" \
      || warn "could not attach IAM policy to $role_name (attach eks/logs/bedrock perms manually)"
  else
    warn "caller is not an assumed role ($caller_arn); ensure your identity has eks:*, logs:*, bedrock:InvokeModel"
  fi

  # 3. Clone the analyzer and install Python deps
  if [[ ! -d "$ANALYZER_DIR/.git" ]]; then
    sub "cloning $ANALYZER_REPO_URL"
    git clone "$ANALYZER_REPO_URL" "$ANALYZER_DIR" || { warn "analyzer clone failed"; return 0; }
  else
    git -C "$ANALYZER_DIR" pull --ff-only || true
  fi

  # Resolve an ACTIVE Claude model. Claude 3.x is retired on Bedrock, so ask
  # Bedrock what's currently active and prefer a Sonnet; fall back to the
  # configured default if the query returns nothing.
  local detected
  detected=$(aws bedrock list-foundation-models --by-provider anthropic --region "$AWS_REGION" \
    --query "modelSummaries[?modelLifecycle.status=='ACTIVE'].modelId" --output text 2>/dev/null \
    | tr '\t' '\n' | grep -i 'sonnet' | tail -1 || true)
  if [[ -n "$detected" ]]; then
    BEDROCK_MODEL_ID="$detected"
    sub "using active Bedrock model: $BEDROCK_MODEL_ID"
  else
    sub "could not auto-detect; using default model: $BEDROCK_MODEL_ID"
    warn "if InvokeModel fails, run: aws bedrock list-foundation-models --by-provider anthropic --query \"modelSummaries[?modelLifecycle.status=='ACTIVE'].modelId\" --output text"
  fi

  # Newer Claude models reject on-demand invoke with a bare model ID and require
  # a cross-region inference profile. If the ID has no region prefix, add 'us.'
  # (matches the us-* regions this lab uses). Leave already-prefixed IDs alone.
  case "$BEDROCK_MODEL_ID" in
    us.*|eu.*|apac.*|global.*) : ;;
    anthropic.*) BEDROCK_MODEL_ID="us.${BEDROCK_MODEL_ID}"
                 sub "using inference profile: $BEDROCK_MODEL_ID" ;;
  esac

  if command -v pip3 >/dev/null 2>&1 || command -v python3 >/dev/null 2>&1; then
    command -v pip3 >/dev/null 2>&1 || { sudo apt-get install -y python3-pip >/dev/null 2>&1 || true; }
    sub "installing analyzer Python deps"
    pip3 install -q -r "$ANALYZER_DIR/requirements.txt" --break-system-packages 2>/dev/null \
      || pip3 install -q -r "$ANALYZER_DIR/requirements.txt" 2>/dev/null \
      || warn "pip install failed; run it manually in $ANALYZER_DIR"
    # Write region + model into .env every run (the repo ships a committed .env,
    # and a stale model ID is the most common analyzer failure). Create from the
    # example if .env is missing, then force the two values.
    [[ -f "$ANALYZER_DIR/.env" ]] || \
      { [[ -f "$ANALYZER_DIR/.env.example" ]] && cp "$ANALYZER_DIR/.env.example" "$ANALYZER_DIR/.env"; } || \
      touch "$ANALYZER_DIR/.env"
    if [[ -f "$ANALYZER_DIR/.env" ]]; then
      grep -q '^AWS_REGION=' "$ANALYZER_DIR/.env" \
        && sed -i "s|^AWS_REGION=.*|AWS_REGION=${AWS_REGION}|" "$ANALYZER_DIR/.env" \
        || echo "AWS_REGION=${AWS_REGION}" >> "$ANALYZER_DIR/.env"
      grep -q '^BEDROCK_MODEL_ID=' "$ANALYZER_DIR/.env" \
        && sed -i "s|^BEDROCK_MODEL_ID=.*|BEDROCK_MODEL_ID=${BEDROCK_MODEL_ID}|" "$ANALYZER_DIR/.env" \
        || echo "BEDROCK_MODEL_ID=${BEDROCK_MODEL_ID}" >> "$ANALYZER_DIR/.env"
    fi
  else
    warn "python3 not found; install python3 + pip to run the analyzer"
  fi

  log "Log analyzer ready in ./$ANALYZER_DIR"
  echo "  IMPORTANT: enable Bedrock model access for $BEDROCK_MODEL_ID in the"
  echo "  Bedrock console (Model access) — this is a one-time manual approval."
  echo "  Then run:  cd $ANALYZER_DIR && python3 eks_log_analyzer.py"
}

# =====================================================================
# Datastores (catalog=MySQL, orders=PostgreSQL+RabbitMQ, carts=DynamoDB,
#             checkout=Redis). Lowest-cost single-AZ sizing.
# =====================================================================
provision_datastores() {
  log "Provisioning backing datastores (this adds ~15-20 min; Aurora/MQ are slow)"

  # --- Shared networking: DB subnet group + datastore security group ---
  # Reuse the two public subnets created earlier. (For a lab this is fine; in
  # production these would be private subnets.)
  if ! aws rds describe-db-subnet-groups --db-subnet-group-name "$DB_SUBNET_GROUP" >/dev/null 2>&1; then
    aws rds create-db-subnet-group \
      --db-subnet-group-name "$DB_SUBNET_GROUP" \
      --db-subnet-group-description "Subnet group for ${CLUSTER_NAME} datastores" \
      --subnet-ids "$PUBLIC_SUBNET_1" "$PUBLIC_SUBNET_2" >/dev/null
  fi

  export DATASTORE_SG="${DATASTORE_SG:-$(find_sg_by_name "$DATASTORE_SG_NAME" "$VPC_ID")}"
  if [[ -z "$DATASTORE_SG" ]]; then
    DATASTORE_SG=$(aws ec2 create-security-group \
      --group-name "$DATASTORE_SG_NAME" \
      --description "Datastore access for ${CLUSTER_NAME} worker nodes" \
      --vpc-id "$VPC_ID" --query "GroupId" --output text)
  fi
  save_state DATASTORE_SG "$DATASTORE_SG"

  # Allow the worker-node security group (cluster SG) to reach the datastores.
  # We authorize the common engine ports from the cluster security group.
  local CLUSTER_SG
  CLUSTER_SG=$(aws eks describe-cluster --name "$CLUSTER_NAME" \
    --query "cluster.resourcesVpcConfig.clusterSecurityGroupId" --output text)
  for PORT in 3306 5432 6379 5671; do
    aws ec2 authorize-security-group-ingress --group-id "$DATASTORE_SG" \
      --protocol tcp --port "$PORT" --source-group "$CLUSTER_SG" >/dev/null 2>&1 || true
  done

  ensure_password CATALOG_DB_PASSWORD
  ensure_password ORDERS_DB_PASSWORD
  ensure_password ORDERS_MQ_PASSWORD

  # --- catalog: RDS MySQL ---
  log "  catalog -> RDS MySQL ($CATALOG_DB_ID)"
  if ! aws rds describe-db-instances --db-instance-identifier "$CATALOG_DB_ID" >/dev/null 2>&1; then
    aws rds create-db-instance \
      --db-instance-identifier "$CATALOG_DB_ID" \
      --db-instance-class "$CATALOG_DB_CLASS" \
      --engine mysql \
      --allocated-storage 20 \
      --db-name "$CATALOG_DB_NAME" \
      --master-username "$CATALOG_DB_USER" \
      --master-user-password "$CATALOG_DB_PASSWORD" \
      --db-subnet-group-name "$DB_SUBNET_GROUP" \
      --vpc-security-group-ids "$DATASTORE_SG" \
      --no-multi-az --no-publicly-accessible \
      --backup-retention-period 0 >/dev/null
  fi
  save_state CATALOG_DB_ID "$CATALOG_DB_ID"

  # --- orders: RDS PostgreSQL ---
  log "  orders -> RDS PostgreSQL ($ORDERS_DB_ID)"
  if ! aws rds describe-db-instances --db-instance-identifier "$ORDERS_DB_ID" >/dev/null 2>&1; then
    aws rds create-db-instance \
      --db-instance-identifier "$ORDERS_DB_ID" \
      --db-instance-class "$ORDERS_DB_CLASS" \
      --engine postgres \
      --allocated-storage 20 \
      --db-name "$ORDERS_DB_NAME" \
      --master-username "$ORDERS_DB_USER" \
      --master-user-password "$ORDERS_DB_PASSWORD" \
      --db-subnet-group-name "$DB_SUBNET_GROUP" \
      --vpc-security-group-ids "$DATASTORE_SG" \
      --no-multi-az --no-publicly-accessible \
      --backup-retention-period 0 >/dev/null
  fi
  save_state ORDERS_DB_ID "$ORDERS_DB_ID"

  # --- checkout: ElastiCache Redis ---
  log "  checkout -> ElastiCache Redis ($CHECKOUT_REDIS_ID)"
  if ! aws elasticache describe-cache-subnet-groups \
       --cache-subnet-group-name "$DB_SUBNET_GROUP" >/dev/null 2>&1; then
    aws elasticache create-cache-subnet-group \
      --cache-subnet-group-name "$DB_SUBNET_GROUP" \
      --cache-subnet-group-description "Subnet group for ${CLUSTER_NAME} redis" \
      --subnet-ids "$PUBLIC_SUBNET_1" "$PUBLIC_SUBNET_2" >/dev/null
  fi
  if ! aws elasticache describe-cache-clusters --cache-cluster-id "$CHECKOUT_REDIS_ID" >/dev/null 2>&1; then
    aws elasticache create-cache-cluster \
      --cache-cluster-id "$CHECKOUT_REDIS_ID" \
      --engine redis \
      --cache-node-type "$CHECKOUT_REDIS_NODE_TYPE" \
      --num-cache-nodes 1 \
      --cache-subnet-group-name "$DB_SUBNET_GROUP" \
      --security-group-ids "$DATASTORE_SG" >/dev/null
  fi
  save_state CHECKOUT_REDIS_ID "$CHECKOUT_REDIS_ID"

  # --- orders messaging: Amazon MQ (RabbitMQ) ---
  log "  orders -> Amazon MQ RabbitMQ ($ORDERS_MQ_NAME)"

  # RabbitMQ doesn't support mq.t3.micro for new brokers in most regions, and
  # the valid set varies by region. Ask AWS what's actually offered and pick the
  # smallest (t3 < m5 < m7g; medium < large < xlarge ...), falling back to the
  # configured default if the query returns nothing.
  local MQ_TYPE
  MQ_TYPE=$(aws mq describe-broker-instance-options \
    --engine-type RABBITMQ \
    --query "BrokerInstanceOptions[?StorageType=='EBS' || StorageType=='EFS'].HostInstanceType" \
    --output text 2>/dev/null | tr '\t' '\n' \
    | sort -t. -k2,2 -k3,3 | head -1 || true)
  [[ -z "$MQ_TYPE" ]] && MQ_TYPE="$ORDERS_MQ_INSTANCE_TYPE"
  sub "using RabbitMQ host instance type: $MQ_TYPE"

  local MQ_ID
  MQ_ID=$(aws mq list-brokers --query "BrokerSummaries[?BrokerName=='${ORDERS_MQ_NAME}'].BrokerId" --output text 2>/dev/null | grep -v '^None$' || true)
  if [[ -z "$MQ_ID" ]]; then
    MQ_ID=$(aws mq create-broker \
      --broker-name "$ORDERS_MQ_NAME" \
      --engine-type RABBITMQ \
      --engine-version 3.13 \
      --host-instance-type "$MQ_TYPE" \
      --deployment-mode SINGLE_INSTANCE \
      --publicly-accessible \
      --auto-minor-version-upgrade \
      --users "Username=${ORDERS_MQ_USER},Password=${ORDERS_MQ_PASSWORD}" \
      --query "BrokerId" --output text)
  fi
  save_state ORDERS_MQ_ID "$MQ_ID"

  # --- carts: DynamoDB ---
  log "  carts -> DynamoDB ($CARTS_DDB_TABLE)"
  if ! aws dynamodb describe-table --table-name "$CARTS_DDB_TABLE" >/dev/null 2>&1; then
    aws dynamodb create-table \
      --table-name "$CARTS_DDB_TABLE" \
      --attribute-definitions AttributeName=id,AttributeType=S \
      --key-schema AttributeName=id,KeyType=HASH \
      --billing-mode PAY_PER_REQUEST >/dev/null
  fi
  save_state CARTS_DDB_TABLE "$CARTS_DDB_TABLE"

  # --- Wait for the slow resources to become available ---
  log "  waiting for RDS instances (10-15 min)..."
  aws rds wait db-instance-available --db-instance-identifier "$CATALOG_DB_ID"
  aws rds wait db-instance-available --db-instance-identifier "$ORDERS_DB_ID"

  log "  waiting for Redis..."
  aws elasticache wait cache-cluster-available --cache-cluster-id "$CHECKOUT_REDIS_ID"

  log "  waiting for Amazon MQ broker (this is the slowest, ~15 min)..."
  # Amazon MQ has no built-in waiter; poll until RUNNING
  local state=""
  for _ in $(seq 1 60); do
    state=$(aws mq describe-broker --broker-id "$MQ_ID" --query "BrokerState" --output text 2>/dev/null || echo "")
    [[ "$state" == "RUNNING" ]] && break
    sleep 30
  done
  [[ "$state" == "RUNNING" ]] || warn "Amazon MQ broker not RUNNING yet (state=$state); secret will use endpoint once available."

  # --- Collect endpoints ---
  local CATALOG_HOST ORDERS_HOST REDIS_HOST MQ_ENDPOINT
  CATALOG_HOST=$(aws rds describe-db-instances --db-instance-identifier "$CATALOG_DB_ID" \
    --query "DBInstances[0].Endpoint.Address" --output text)
  ORDERS_HOST=$(aws rds describe-db-instances --db-instance-identifier "$ORDERS_DB_ID" \
    --query "DBInstances[0].Endpoint.Address" --output text)
  REDIS_HOST=$(aws elasticache describe-cache-clusters --cache-cluster-id "$CHECKOUT_REDIS_ID" \
    --show-cache-node-info --query "CacheClusters[0].CacheNodes[0].Endpoint.Address" --output text)
  MQ_ENDPOINT=$(aws mq describe-broker --broker-id "$MQ_ID" \
    --query "BrokerInstances[0].Endpoints[0]" --output text 2>/dev/null || echo "")

  # --- Write Kubernetes secrets the app reads (idempotent via apply) ---
  log "  writing connection secrets into namespace $APP_NAMESPACE"
  kubectl create namespace "$APP_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -

  kubectl create secret generic catalog-db -n "$APP_NAMESPACE" \
    --from-literal=endpoint="$CATALOG_HOST" \
    --from-literal=name="$CATALOG_DB_NAME" \
    --from-literal=username="$CATALOG_DB_USER" \
    --from-literal=password="$CATALOG_DB_PASSWORD" \
    --dry-run=client -o yaml | kubectl apply -f -

  kubectl create secret generic orders-db -n "$APP_NAMESPACE" \
    --from-literal=endpoint="$ORDERS_HOST" \
    --from-literal=name="$ORDERS_DB_NAME" \
    --from-literal=username="$ORDERS_DB_USER" \
    --from-literal=password="$ORDERS_DB_PASSWORD" \
    --dry-run=client -o yaml | kubectl apply -f -

  kubectl create secret generic checkout-redis -n "$APP_NAMESPACE" \
    --from-literal=endpoint="$REDIS_HOST" \
    --from-literal=port="6379" \
    --dry-run=client -o yaml | kubectl apply -f -

  kubectl create secret generic orders-mq -n "$APP_NAMESPACE" \
    --from-literal=endpoint="$MQ_ENDPOINT" \
    --from-literal=username="$ORDERS_MQ_USER" \
    --from-literal=password="$ORDERS_MQ_PASSWORD" \
    --dry-run=client -o yaml | kubectl apply -f -

  kubectl create secret generic carts-dynamodb -n "$APP_NAMESPACE" \
    --from-literal=table="$CARTS_DDB_TABLE" \
    --from-literal=region="$AWS_REGION" \
    --dry-run=client -o yaml | kubectl apply -f -

  log "Datastores ready. Endpoints stored as secrets: catalog-db, orders-db, checkout-redis, orders-mq, carts-dynamodb"
}

# =====================================================================
# Cleanup
# =====================================================================
cleanup() {
  require_tools
  load_state
  # If the state file is gone, recover resource IDs from tags/names so cleanup
  # still works (and can be safely re-run after a partial teardown).
  VPC_ID="${VPC_ID:-$(find_vpc_by_name "${CLUSTER_NAME}-vpc")}"
  PUBLIC_SUBNET_1="${PUBLIC_SUBNET_1:-$(find_subnet_by_name "${CLUSTER_NAME}-public-1")}"
  PUBLIC_SUBNET_2="${PUBLIC_SUBNET_2:-$(find_subnet_by_name "${CLUSTER_NAME}-public-2")}"
  IGW_ID="${IGW_ID:-$(find_igw_by_name "${CLUSTER_NAME}-igw")}"
  ROUTE_TABLE_ID="${ROUTE_TABLE_ID:-$(find_rtb_by_name "${CLUSTER_NAME}-rt")}"
  if [[ -n "${VPC_ID:-}" ]]; then
    CLUSTER_CONTROL_SG="${CLUSTER_CONTROL_SG:-$(find_sg_by_name "${CLUSTER_NAME}-control-sg" "$VPC_ID")}"
  fi
  # Detect an existing node group even if state didn't record it
  if [[ -z "${NODE_GROUP_NAME:-}" ]] && aws eks describe-nodegroup \
       --cluster-name "$CLUSTER_NAME" --nodegroup-name "${CLUSTER_NAME}-ng" >/dev/null 2>&1; then
    NODE_GROUP_NAME="${CLUSTER_NAME}-ng"
  fi

  log "Cleaning up resources for cluster $CLUSTER_NAME"

  try kubectl delete namespace "$APP_NAMESPACE" --ignore-not-found

  # ---- Tear down datastores first (they hold ENIs in the subnets/SG) ----
  log "Deleting datastores"
  try aws rds delete-db-instance --db-instance-identifier "${CATALOG_DB_ID:-${CLUSTER_NAME}-catalog-mysql}" --skip-final-snapshot --delete-automated-backups
  try aws rds delete-db-instance --db-instance-identifier "${ORDERS_DB_ID:-${CLUSTER_NAME}-orders-pg}" --skip-final-snapshot --delete-automated-backups
  try aws elasticache delete-cache-cluster --cache-cluster-id "${CHECKOUT_REDIS_ID:-${CLUSTER_NAME}-checkout-redis}"
  try aws dynamodb delete-table --table-name "${CARTS_DDB_TABLE:-${CLUSTER_NAME}-carts}"

  # Amazon MQ broker
  local MQ_ID="${ORDERS_MQ_ID:-}"
  if [[ -z "$MQ_ID" ]]; then
    MQ_ID=$(aws mq list-brokers --query "BrokerSummaries[?BrokerName=='${ORDERS_MQ_NAME}'].BrokerId" --output text 2>/dev/null | grep -v '^None$' || true)
  fi
  [[ -n "$MQ_ID" ]] && try aws mq delete-broker --broker-id "$MQ_ID"

  # Wait for the RDS instances to actually be gone before deleting their SG/subnets
  log "Waiting for datastores to finish deleting (so their ENIs release)..."
  try aws rds wait db-instance-deleted --db-instance-identifier "${CATALOG_DB_ID:-${CLUSTER_NAME}-catalog-mysql}"
  try aws rds wait db-instance-deleted --db-instance-identifier "${ORDERS_DB_ID:-${CLUSTER_NAME}-orders-pg}"

  # Subnet groups (RDS + ElastiCache share the same name)
  try aws rds delete-db-subnet-group --db-subnet-group-name "$DB_SUBNET_GROUP"
  try aws elasticache delete-cache-subnet-group --cache-subnet-group-name "$DB_SUBNET_GROUP"

  # Datastore security group
  DATASTORE_SG="${DATASTORE_SG:-}"
  if [[ -z "$DATASTORE_SG" && -n "${VPC_ID:-}" ]]; then
    DATASTORE_SG=$(find_sg_by_name "$DATASTORE_SG_NAME" "$VPC_ID")
  fi
  [[ -n "$DATASTORE_SG" ]] && try aws ec2 delete-security-group --group-id "$DATASTORE_SG"

  # Delete the managed node group first; the cluster can't be deleted while it exists
  if [[ -n "${NODE_GROUP_NAME:-}" ]]; then
    try aws eks delete-nodegroup --cluster-name "$CLUSTER_NAME" --nodegroup-name "$NODE_GROUP_NAME"
    try aws eks wait nodegroup-deleted --cluster-name "$CLUSTER_NAME" --nodegroup-name "$NODE_GROUP_NAME"
  fi

  try aws eks delete-cluster --name "$CLUSTER_NAME"
  try aws eks wait cluster-deleted --name "$CLUSTER_NAME"

  for POLICY in AmazonEKSWorkerNodePolicy AmazonEKS_CNI_Policy AmazonEC2ContainerRegistryReadOnly; do
    try aws iam detach-role-policy --role-name "$NODE_ROLE_NAME" --policy-arn "arn:aws:iam::aws:policy/${POLICY}"
  done
  try aws iam delete-role --role-name "$NODE_ROLE_NAME"
  try aws iam detach-role-policy --role-name "$CLUSTER_ROLE_NAME" --policy-arn arn:aws:iam::aws:policy/AmazonEKSClusterPolicy
  try aws iam delete-role --role-name "$CLUSTER_ROLE_NAME"

  [[ -n "${CLUSTER_CONTROL_SG:-}" ]] && try aws ec2 delete-security-group --group-id "$CLUSTER_CONTROL_SG"

  try aws ec2 delete-key-pair --key-name "$KEY_NAME"
  rm -f "$KEY_FILE"

  if [[ -n "${IGW_ID:-}" ]]; then
    try aws ec2 detach-internet-gateway --internet-gateway-id "$IGW_ID" --vpc-id "$VPC_ID"
    try aws ec2 delete-internet-gateway --internet-gateway-id "$IGW_ID"
  fi
  [[ -n "${PUBLIC_SUBNET_1:-}" ]] && try aws ec2 delete-subnet --subnet-id "$PUBLIC_SUBNET_1"
  [[ -n "${PUBLIC_SUBNET_2:-}" ]] && try aws ec2 delete-subnet --subnet-id "$PUBLIC_SUBNET_2"
  [[ -n "${ROUTE_TABLE_ID:-}" ]] && try aws ec2 delete-route-table --route-table-id "$ROUTE_TABLE_ID"
  try aws ec2 delete-vpc --vpc-id "$VPC_ID"

  # ECR repositories (and their images)
  for svc in $SERVICES; do
    try aws ecr delete-repository --repository-name "retail-store/$svc" --force --region "$AWS_REGION"
  done

  # Log-analyzer inline IAM policy (best-effort; role may be an instance role)
  local caller_arn role_name
  caller_arn=$(aws sts get-caller-identity --query Arn --output text 2>/dev/null || true)
  if [[ "$caller_arn" == *":assumed-role/"* ]]; then
    role_name=$(echo "$caller_arn" | sed -E 's#.*:assumed-role/([^/]+)/.*#\1#')
    try aws iam delete-role-policy --role-name "$role_name" --policy-name "EKSLogAnalyzerBedrock"
  fi

  rm -f "$STATE_FILE"
  log "Cleanup complete."
}

# =====================================================================
# Entry point
# =====================================================================
case "${1:-}" in
  deploy)  deploy ;;
  cleanup) cleanup ;;
  *) echo "Usage: $0 {deploy|cleanup}"; exit 1 ;;
esac
