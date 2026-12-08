#!/bin/bash
# Create AWS VPC setup with Ubuntu 24.04 project instances
# private servers get internet through proxy (squid) running on bastion
# usage: ./aws_vpc_final.sh        (create)
#        ./aws_vpc_final.sh delete (delete everything)

set -e

# Default to the user's AWS region; EC2 metadata (when available) takes precedence.
REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-ap-southeast-2}}"

# detect the region of this server by itself
TOKEN=$(curl -s -m 3 -X PUT http://169.254.169.254/latest/api/token -H "X-aws-ec2-metadata-token-ttl-seconds: 60" || true)
DETECTED=$(curl -s -m 3 -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/placement/region || true)
if echo "$DETECTED" | grep -Eq '^[a-z]+(-[a-z]+)+-[0-9]+$'; then
    REGION=$DETECTED
fi
export AWS_DEFAULT_REGION=$REGION
echo "Using region: $REGION"
echo "Project EC2 operating system: Ubuntu 24.04"
# Reuse the existing private key. Never generate a replacement key here.
KEY_NAME="devops-key"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
KEY_FILE=""
for candidate in "$SCRIPT_DIR/devops-key.pem" "$HOME/devops-key.pem"; do
    if [ -f "$candidate" ]; then
        KEY_FILE="$candidate"
        break
    fi
done
if [ -z "$KEY_FILE" ]; then
    echo "ERROR: devops-key.pem was not found. Put your existing key beside this script or in $HOME."
    exit 1
fi
chmod 400 "$KEY_FILE"
PUBKEY_FILE="$(mktemp)"
trap 'rm -f "$PUBKEY_FILE"' EXIT
ssh-keygen -y -f "$KEY_FILE" > "$PUBKEY_FILE"
PUBKEY="$(cat "$PUBKEY_FILE")"
if [ -z "$PUBKEY" ]; then
    echo "ERROR: Could not derive the public key from $KEY_FILE."
    exit 1
fi

# ---------- check packages ----------
echo "Checking packages..."

if which apt-get > /dev/null 2>&1; then
    INSTALL="sudo apt-get install -y"
    sudo apt-get update -y > /dev/null
else
    INSTALL="sudo yum install -y"
fi

for pkg in curl unzip jq; do
    if ! which $pkg > /dev/null 2>&1; then
        echo "$pkg is not installed, installing..."
        $INSTALL $pkg
    else
        echo "$pkg is already installed"
    fi
done

if ! which aws > /dev/null 2>&1; then
    echo "aws cli is not installed, installing..."
    curl -s "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o awscliv2.zip
    unzip -q awscliv2.zip
    sudo ./aws/install
    rm -rf aws awscliv2.zip
else
    echo "aws cli is already installed"
fi

# ---------- find aws credentials ----------
# order: already configured / env variables / iam role -> keys file -> ask once
if aws sts get-caller-identity > /dev/null 2>&1; then
    echo "AWS credentials found"
else
    echo "AWS credentials not found, looking for aws_keys.txt ..."
    KEYFILE="$(dirname "$0")/aws_keys.txt"

    if [ -f "$KEYFILE" ]; then
        echo "Found $KEYFILE"
        . "$KEYFILE"
        METHOD=2
    else
        echo "How do you want to login?"
        echo "1) Browser login (aws login) - no keys needed"
        echo "2) Type access key and secret key"
        read -p "Enter 1 or 2: " METHOD
    fi

    if [ "$METHOD" == "1" ]; then
        aws configure set region $REGION
        aws login
    else
        if [ -z "$AWS_KEY" ]; then
            read -p "Access Key ID: " AWS_KEY
            read -s -p "Secret Access Key: " AWS_SECRET
            echo ""
        fi
        aws configure set aws_access_key_id "$AWS_KEY"
        aws configure set aws_secret_access_key "$AWS_SECRET"
        aws configure set region $REGION
        aws configure set output json
    fi

    if ! aws sts get-caller-identity > /dev/null 2>&1; then
        echo "Login failed or no permission, please check and run again"
        exit 1
    fi
    echo "Login saved, you will not be asked again"
fi
echo "AWS login ok"

# ---------- identify and protect the AWS account ----------
IDENTITY_JSON=$(aws sts get-caller-identity --output json)
ACCOUNT_ID=$(printf '%s' "$IDENTITY_JSON" | jq -r '.Account')
CALLER_ARN=$(printf '%s' "$IDENTITY_JSON" | jq -r '.Arn')
ACTIVE_PROFILE="${AWS_PROFILE:-default}"

echo ""
echo "========== AWS TARGET DETECTED =========="
echo "Account ID : $ACCOUNT_ID"
echo "Caller ARN : $CALLER_ARN"
echo "Region     : $REGION"
echo "Profile    : $ACTIVE_PROFILE"

# Optional safety lock. Set EXPECTED_AWS_ACCOUNT_ID to prevent running
# this script against an unintended AWS account.
if [ -n "${EXPECTED_AWS_ACCOUNT_ID:-}" ] && [ "$ACCOUNT_ID" != "$EXPECTED_AWS_ACCOUNT_ID" ]; then
    echo "ERROR: Wrong AWS account. Expected $EXPECTED_AWS_ACCOUNT_ID but credentials point to $ACCOUNT_ID."
    echo "Switch AWS profile/role or correct EXPECTED_AWS_ACCOUNT_ID, then run again."
    exit 1
fi

# Interactive users must confirm the detected account. Automation should
# set EXPECTED_AWS_ACCOUNT_ID explicitly (for example, in GitHub Actions).
if [ -t 0 ]; then
    read -r -p "Continue using AWS account $ACCOUNT_ID in $REGION? [y/N]: " CONFIRM_ACCOUNT
    case "$CONFIRM_ACCOUNT" in
        y|Y|yes|YES) ;;
        *) echo "Cancelled. No AWS resources were changed."; exit 1 ;;
    esac
else
    if [ -z "${EXPECTED_AWS_ACCOUNT_ID:-}" ]; then
        echo "ERROR: Non-interactive run detected (for example, GitHub Actions)."
        echo "Set EXPECTED_AWS_ACCOUNT_ID to the AWS account this workflow is allowed to use."
        exit 1
    fi
fi

# ---------- delete part ----------
if [ "$1" == "delete" ]; then
    echo "Deleting everything..."

    VPC1=$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=vpc1" --query "Vpcs[0].VpcId" --output text)
    VPC2=$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=vpc2" --query "Vpcs[0].VpcId" --output text)

    IDS=$(aws ec2 describe-instances --filters "Name=tag:Name,Values=bastion,private-1,private-2" "Name=instance-state-name,Values=pending,running,stopping,stopped" --query "Reservations[].Instances[].InstanceId" --output text)
    if [ -n "$IDS" ]; then
        aws ec2 terminate-instances --instance-ids $IDS > /dev/null
        aws ec2 wait instance-terminated --instance-ids $IDS
        echo "Instances deleted"
    fi
    sleep 10

    EPS=$(aws ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=$VPC1,$VPC2" --query "VpcEndpoints[].VpcEndpointId" --output text)
    if [ -n "$EPS" ]; then
        aws ec2 delete-vpc-endpoints --vpc-endpoint-ids $EPS > /dev/null
        sleep 5
        echo "S3 endpoints deleted"
    fi

    PEER=$(aws ec2 describe-vpc-peering-connections --filters "Name=tag:Name,Values=vpc1-vpc2-peering" "Name=status-code,Values=active,pending-acceptance" --query "VpcPeeringConnections[0].VpcPeeringConnectionId" --output text)
    if [ "$PEER" != "None" ]; then
        aws ec2 delete-vpc-peering-connection --vpc-peering-connection-id $PEER > /dev/null
    fi

    # bastion-sg must be last because private1-sg uses it
    for name in private1-sg private2-sg bastion-sg; do
        SG=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$name" --query "SecurityGroups[0].GroupId" --output text)
        if [ "$SG" != "None" ]; then
            aws ec2 delete-security-group --group-id $SG
        fi
    done

    for name in vpc1-public-subnet vpc1-private-subnet vpc2-private-subnet; do
        SN=$(aws ec2 describe-subnets --filters "Name=tag:Name,Values=$name" --query "Subnets[0].SubnetId" --output text)
        if [ "$SN" != "None" ]; then
            aws ec2 delete-subnet --subnet-id $SN
        fi
    done

    for name in vpc1-public-rt vpc1-private-rt vpc2-private-rt; do
        RT=$(aws ec2 describe-route-tables --filters "Name=tag:Name,Values=$name" --query "RouteTables[0].RouteTableId" --output text)
        if [ "$RT" != "None" ]; then
            aws ec2 delete-route-table --route-table-id $RT
        fi
    done

    IGW=$(aws ec2 describe-internet-gateways --filters "Name=tag:Name,Values=vpc1-igw" --query "InternetGateways[0].InternetGatewayId" --output text)
    if [ "$IGW" != "None" ]; then
        aws ec2 detach-internet-gateway --internet-gateway-id $IGW --vpc-id $VPC1
        aws ec2 delete-internet-gateway --internet-gateway-id $IGW
    fi

    for V in $VPC1 $VPC2; do
        if [ "$V" != "None" ]; then
            aws ec2 delete-vpc --vpc-id $V
        fi
    done

    ALLOC_B=$(aws ec2 describe-addresses --filters "Name=tag:Name,Values=bastion-eip" --query "Addresses[0].AllocationId" --output text)
    if [ "$ALLOC_B" != "None" ]; then
        aws ec2 release-address --allocation-id $ALLOC_B
        echo "Bastion elastic ip released"
    fi

    aws iam remove-role-from-instance-profile --instance-profile-name ec2-s3-profile --role-name ec2-s3-role 2>/dev/null || true
    aws iam delete-instance-profile --instance-profile-name ec2-s3-profile 2>/dev/null || true
    aws iam detach-role-policy --role-name ec2-s3-role --policy-arn arn:aws:iam::aws:policy/AmazonS3FullAccess 2>/dev/null || true
    aws iam delete-role --role-name ec2-s3-role 2>/dev/null || true

    # Keep the user's pre-existing devops-key key pair and private key intact.
    rm -f $HOME/.vpc_setup_done $HOME/ssh_commands.txt
    echo "All deleted"
    exit 0
fi


# ---------- keep this server's ip fixed (elastic ip) ----------
MY_ID=$(curl -s -m 3 -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/instance-id || true)

if echo "$MY_ID" | grep -q '^i-'; then
    echo "This server is $MY_ID"

    # allow the ip i am connected from on this server's security group
    CLIENT_IP=$(echo $SSH_CLIENT | cut -d' ' -f1)
    if [ -n "$CLIENT_IP" ]; then
        MY_SG=$(aws ec2 describe-instances --instance-ids $MY_ID --query "Reservations[0].Instances[0].SecurityGroups[0].GroupId" --output text)
        aws ec2 authorize-security-group-ingress --group-id $MY_SG --protocol tcp --port 22 --cidr $CLIENT_IP/32 > /dev/null 2>&1 || true
        echo "SSH allowed from $CLIENT_IP"
    fi

    MY_EIP=$(aws ec2 describe-addresses --filters "Name=instance-id,Values=$MY_ID" --query "Addresses[0].PublicIp" --output text)
    if [ "$MY_EIP" == "None" ]; then
        ALLOC=$(aws ec2 allocate-address --domain vpc --query "AllocationId" --output text)
        aws ec2 create-tags --resources $ALLOC --tags Key=Name,Value=ubuntu-server-eip
        aws ec2 associate-address --instance-id $MY_ID --allocation-id $ALLOC > /dev/null
        MY_EIP=$(aws ec2 describe-addresses --allocation-ids $ALLOC --query "Addresses[0].PublicIp" --output text)
        echo ""
        echo "Fixed (elastic) ip $MY_EIP is now attached to this server."
        echo "It will not change after stop/start. Your ssh connection will drop."
        echo "Connect again with:  ssh -i <your-key>.pem ubuntu@$MY_EIP"
        echo "and run ./auto.sh again."
        exit 0
    fi
    echo "This server already has a fixed ip: $MY_EIP"
else
    echo "Not running on ec2, skipping fixed ip step"
fi


# ---------- VPC 1 ----------
VPC1=$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=vpc1" --query "Vpcs[0].VpcId" --output text)
if [ "$VPC1" == "None" ]; then
    VPC1=$(aws ec2 create-vpc --cidr-block 10.0.0.0/16 --query "Vpc.VpcId" --output text)
    aws ec2 create-tags --resources $VPC1 --tags Key=Name,Value=vpc1
    echo "VPC1 created: $VPC1"
else
    echo "VPC1 already exists: $VPC1"
fi

# public subnet
PUB1=$(aws ec2 describe-subnets --filters "Name=tag:Name,Values=vpc1-public-subnet" --query "Subnets[0].SubnetId" --output text)
if [ "$PUB1" == "None" ]; then
    PUB1=$(aws ec2 create-subnet --vpc-id $VPC1 --cidr-block 10.0.1.0/24 --availability-zone ${REGION}a --query "Subnet.SubnetId" --output text)
    aws ec2 create-tags --resources $PUB1 --tags Key=Name,Value=vpc1-public-subnet
    aws ec2 modify-subnet-attribute --subnet-id $PUB1 --map-public-ip-on-launch
    echo "Public subnet created: $PUB1"
else
    echo "Public subnet already exists: $PUB1"
fi

# Ensure instances launched in this subnet receive a public IPv4 address.
aws ec2 modify-subnet-attribute --subnet-id "$PUB1" --map-public-ip-on-launch

# private subnet
PRIV1=$(aws ec2 describe-subnets --filters "Name=tag:Name,Values=vpc1-private-subnet" --query "Subnets[0].SubnetId" --output text)
if [ "$PRIV1" == "None" ]; then
    PRIV1=$(aws ec2 create-subnet --vpc-id $VPC1 --cidr-block 10.0.2.0/24 --availability-zone ${REGION}a --query "Subnet.SubnetId" --output text)
    aws ec2 create-tags --resources $PRIV1 --tags Key=Name,Value=vpc1-private-subnet
    echo "Private subnet created: $PRIV1"
else
    echo "Private subnet already exists: $PRIV1"
fi

# internet gateway
IGW=$(aws ec2 describe-internet-gateways --filters "Name=tag:Name,Values=vpc1-igw" --query "InternetGateways[0].InternetGatewayId" --output text)
if [ "$IGW" == "None" ]; then
    IGW=$(aws ec2 create-internet-gateway --query "InternetGateway.InternetGatewayId" --output text)
    aws ec2 create-tags --resources $IGW --tags Key=Name,Value=vpc1-igw
    aws ec2 attach-internet-gateway --internet-gateway-id $IGW --vpc-id $VPC1
    echo "Internet gateway created: $IGW"
else
    echo "Internet gateway already exists: $IGW"
fi

# Ensure the existing Internet Gateway is actually attached to VPC1.
IGW_ATTACHED=$(aws ec2 describe-internet-gateways --internet-gateway-ids "$IGW" \
    --query "InternetGateways[0].Attachments[?VpcId=='$VPC1'].State | [0]" --output text)
if [ "$IGW_ATTACHED" == "None" ]; then
    OTHER_VPC=$(aws ec2 describe-internet-gateways --internet-gateway-ids "$IGW" \
        --query "InternetGateways[0].Attachments[0].VpcId" --output text)
    if [ "$OTHER_VPC" == "None" ]; then
        echo "Internet Gateway $IGW exists but is detached; attaching it to $VPC1..."
        aws ec2 attach-internet-gateway --internet-gateway-id "$IGW" --vpc-id "$VPC1"
    else
        echo "ERROR: Internet Gateway $IGW is attached to $OTHER_VPC, not $VPC1."
        echo "It cannot be attached to two VPCs. Review the gateway before continuing."
        exit 1
    fi
else
    echo "Internet Gateway $IGW is already attached to $VPC1"
fi

# public route table
RT_PUB=$(aws ec2 describe-route-tables --filters "Name=tag:Name,Values=vpc1-public-rt" --query "RouteTables[0].RouteTableId" --output text)
if [ "$RT_PUB" == "None" ]; then
    RT_PUB=$(aws ec2 create-route-table --vpc-id $VPC1 --query "RouteTable.RouteTableId" --output text)
    aws ec2 create-tags --resources $RT_PUB --tags Key=Name,Value=vpc1-public-rt
    aws ec2 associate-route-table --route-table-id $RT_PUB --subnet-id $PUB1 > /dev/null
    echo "Public route table created: $RT_PUB"
else
    echo "Public route table already exists: $RT_PUB"
fi

# Make sure the public subnet is explicitly associated with this public route table.
PUB_ASSOC=$(aws ec2 describe-route-tables --filters "Name=association.subnet-id,Values=$PUB1" --query "RouteTables[0].Associations[?SubnetId=='$PUB1'].RouteTableAssociationId | [0]" --output text)
if [ "$PUB_ASSOC" == "None" ]; then
    aws ec2 associate-route-table --route-table-id "$RT_PUB" --subnet-id "$PUB1" > /dev/null
    echo "Associated public subnet $PUB1 with $RT_PUB"
else
    PUB_ASSOC_RT=$(aws ec2 describe-route-tables --filters "Name=association.subnet-id,Values=$PUB1" --query "RouteTables[0].RouteTableId" --output text)
    if [ "$PUB_ASSOC_RT" != "$RT_PUB" ]; then
        echo "Public subnet is associated with $PUB_ASSOC_RT; moving it to $RT_PUB"
        aws ec2 disassociate-route-table --association-id "$PUB_ASSOC"
        aws ec2 associate-route-table --route-table-id "$RT_PUB" --subnet-id "$PUB1" > /dev/null
    fi
fi

# Create the internet route, or repair it if it points to the wrong target.
DEFAULT_GW=$(aws ec2 describe-route-tables --route-table-ids "$RT_PUB" --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0'].GatewayId | [0]" --output text)
if [ "$DEFAULT_GW" == "None" ]; then
    aws ec2 create-route --route-table-id "$RT_PUB" --destination-cidr-block 0.0.0.0/0 --gateway-id "$IGW" > /dev/null
elif [ "$DEFAULT_GW" != "$IGW" ]; then
    echo "Correcting public default route from $DEFAULT_GW to $IGW"
    aws ec2 replace-route --route-table-id "$RT_PUB" --destination-cidr-block 0.0.0.0/0 --gateway-id "$IGW"
fi

# private route table
RT_PRIV1=$(aws ec2 describe-route-tables --filters "Name=tag:Name,Values=vpc1-private-rt" --query "RouteTables[0].RouteTableId" --output text)
if [ "$RT_PRIV1" == "None" ]; then
    RT_PRIV1=$(aws ec2 create-route-table --vpc-id $VPC1 --query "RouteTable.RouteTableId" --output text)
    aws ec2 create-tags --resources $RT_PRIV1 --tags Key=Name,Value=vpc1-private-rt
    aws ec2 associate-route-table --route-table-id $RT_PRIV1 --subnet-id $PRIV1 > /dev/null
    echo "Private route table created: $RT_PRIV1"
else
    echo "Private route table already exists: $RT_PRIV1"
fi


# ---------- VPC 2 ----------
VPC2=$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=vpc2" --query "Vpcs[0].VpcId" --output text)
if [ "$VPC2" == "None" ]; then
    VPC2=$(aws ec2 create-vpc --cidr-block 10.1.0.0/16 --query "Vpc.VpcId" --output text)
    aws ec2 create-tags --resources $VPC2 --tags Key=Name,Value=vpc2
    echo "VPC2 created: $VPC2"
else
    echo "VPC2 already exists: $VPC2"
fi

PRIV2=$(aws ec2 describe-subnets --filters "Name=tag:Name,Values=vpc2-private-subnet" --query "Subnets[0].SubnetId" --output text)
if [ "$PRIV2" == "None" ]; then
    PRIV2=$(aws ec2 create-subnet --vpc-id $VPC2 --cidr-block 10.1.1.0/24 --availability-zone ${REGION}a --query "Subnet.SubnetId" --output text)
    aws ec2 create-tags --resources $PRIV2 --tags Key=Name,Value=vpc2-private-subnet
    echo "VPC2 private subnet created: $PRIV2"
else
    echo "VPC2 private subnet already exists: $PRIV2"
fi

RT_PRIV2=$(aws ec2 describe-route-tables --filters "Name=tag:Name,Values=vpc2-private-rt" --query "RouteTables[0].RouteTableId" --output text)
if [ "$RT_PRIV2" == "None" ]; then
    RT_PRIV2=$(aws ec2 create-route-table --vpc-id $VPC2 --query "RouteTable.RouteTableId" --output text)
    aws ec2 create-tags --resources $RT_PRIV2 --tags Key=Name,Value=vpc2-private-rt
    aws ec2 associate-route-table --route-table-id $RT_PRIV2 --subnet-id $PRIV2 > /dev/null
    echo "VPC2 route table created: $RT_PRIV2"
else
    echo "VPC2 route table already exists: $RT_PRIV2"
fi


# ---------- peering between vpc1 and vpc2 ----------
PEER=$(aws ec2 describe-vpc-peering-connections --filters "Name=tag:Name,Values=vpc1-vpc2-peering" "Name=status-code,Values=active,pending-acceptance" --query "VpcPeeringConnections[0].VpcPeeringConnectionId" --output text)
if [ "$PEER" == "None" ]; then
    PEER=$(aws ec2 create-vpc-peering-connection --vpc-id $VPC1 --peer-vpc-id $VPC2 --query "VpcPeeringConnection.VpcPeeringConnectionId" --output text)
    aws ec2 create-tags --resources $PEER --tags Key=Name,Value=vpc1-vpc2-peering
    sleep 5
    aws ec2 accept-vpc-peering-connection --vpc-peering-connection-id $PEER > /dev/null
    echo "Peering created: $PEER"
else
    echo "Peering already exists: $PEER"
fi

# routes for both sides (public rt also needs route to vpc2 so bastion can reply)
aws ec2 create-route --route-table-id $RT_PUB --destination-cidr-block 10.1.0.0/16 --vpc-peering-connection-id $PEER > /dev/null 2>&1 || true
aws ec2 create-route --route-table-id $RT_PRIV1 --destination-cidr-block 10.1.0.0/16 --vpc-peering-connection-id $PEER > /dev/null 2>&1 || true
aws ec2 create-route --route-table-id $RT_PRIV2 --destination-cidr-block 10.0.0.0/16 --vpc-peering-connection-id $PEER > /dev/null 2>&1 || true


# ---------- s3 endpoints (one for each vpc) ----------
EP1=$(aws ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=$VPC1" "Name=service-name,Values=com.amazonaws.$REGION.s3" --query "VpcEndpoints[0].VpcEndpointId" --output text)
if [ "$EP1" == "None" ]; then
    EP1=$(aws ec2 create-vpc-endpoint --vpc-id $VPC1 --service-name com.amazonaws.$REGION.s3 --route-table-ids $RT_PRIV1 --query "VpcEndpoint.VpcEndpointId" --output text)
    echo "S3 endpoint created for VPC1: $EP1"
else
    echo "S3 endpoint for VPC1 already exists: $EP1"
fi

EP2=$(aws ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=$VPC2" "Name=service-name,Values=com.amazonaws.$REGION.s3" --query "VpcEndpoints[0].VpcEndpointId" --output text)
if [ "$EP2" == "None" ]; then
    EP2=$(aws ec2 create-vpc-endpoint --vpc-id $VPC2 --service-name com.amazonaws.$REGION.s3 --route-table-ids $RT_PRIV2 --query "VpcEndpoint.VpcEndpointId" --output text)
    echo "S3 endpoint created for VPC2: $EP2"
else
    echo "S3 endpoint for VPC2 already exists: $EP2"
fi


# ---------- security groups ----------
# Find the public IP of the computer that is running this script.
# Each laptop running the script locally detects its own public IP.
# GitHub Actions must use SSH_ALLOWED_CIDR because the runner IP is not
# the same as the user's laptop IP.
is_valid_ipv4() {
    local ip="$1" part
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS='.' read -r -a parts <<< "$ip"
    for part in "${parts[@]}"; do
        (( part >= 0 && part <= 255 )) || return 1
    done
}

if [ -n "${SSH_ALLOWED_CIDR:-}" ]; then
    # Use an explicitly supplied address (recommended for CI/CD).
    :
elif [ "${GITHUB_ACTIONS:-false}" = "true" ]; then
    echo "ERROR: GitHub Actions cannot automatically know your laptop's public IP."
    echo "Add a GitHub Actions secret named SSH_ALLOWED_CIDR with your laptop IP and /32."
    echo "Example value: 203.0.113.10/32"
    exit 1
else
    CLIENT_IP="${SSH_CLIENT%% *}"

    # SSH_CLIENT is available when running this script through an SSH session.
    # Otherwise, detect the public IP of the current laptop/network.
    if ! is_valid_ipv4 "$CLIENT_IP"; then
        CLIENT_IP=$(curl -fsS --max-time 10 https://checkip.amazonaws.com 2>/dev/null | tr -d '[:space:]' || true)
    fi

    if ! is_valid_ipv4 "$CLIENT_IP"; then
        echo "Could not automatically detect your public IPv4 address."
        read -r -p "Enter your public IPv4 address (without /32): " CLIENT_IP
    else
        echo ""
        echo "Detected public IP for this computer: $CLIENT_IP"
        read -r -p "Use this IP for SSH access? [Y/n]: " CONFIRM_IP
        if [[ "$CONFIRM_IP" =~ ^[Nn]$ ]]; then
            read -r -p "Enter the correct public IPv4 address (without /32): " CLIENT_IP
        fi
    fi

    if ! is_valid_ipv4 "$CLIENT_IP"; then
        echo "ERROR: '$CLIENT_IP' is not a valid IPv4 address."
        exit 1
    fi
    SSH_ALLOWED_CIDR="$CLIENT_IP/32"
fi

# SSH access must be restricted to one IPv4 address (/32).
if [[ "$SSH_ALLOWED_CIDR" =~ ^(([0-9]{1,3}\.){3}[0-9]{1,3})/32$ ]]; then
    CHECK_IP="${BASH_REMATCH[1]}"
    if ! is_valid_ipv4 "$CHECK_IP"; then
        echo "ERROR: SSH_ALLOWED_CIDR contains an invalid IPv4 address."
        exit 1
    fi
else
    echo "ERROR: SSH_ALLOWED_CIDR must be one IPv4 address ending in /32."
    echo "Example: SSH_ALLOWED_CIDR=203.0.113.10/32"
    exit 1
fi

echo ""
echo "The Bastion SSH rule will allow: $SSH_ALLOWED_CIDR"
echo "The script will replace previous SSH source IP rules in its managed bastion-sg."

SG_BASTION=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=bastion-sg" "Name=vpc-id,Values=$VPC1" --query "SecurityGroups[0].GroupId" --output text)
if [ "$SG_BASTION" == "None" ]; then
    SG_BASTION=$(aws ec2 create-security-group --group-name bastion-sg --description "bastion sg" --vpc-id $VPC1 --query "GroupId" --output text)
    echo "Bastion SG created: $SG_BASTION"
else
    echo "Bastion SG already exists: $SG_BASTION"
fi
# Remove old SSH rules from this managed Bastion SG. This prevents a previous
# GitHub runner IP (or an old laptop IP) from remaining as an SSH source.
OLD_SSH_RULES=$(aws ec2 describe-security-group-rules \
    --filters "Name=group-id,Values=$SG_BASTION" \
    --query "SecurityGroupRules[?IsEgress==\`false\` && IpProtocol==\`tcp\` && FromPort==\`22\` && ToPort==\`22\`].SecurityGroupRuleId" \
    --output text)
if [ -n "$OLD_SSH_RULES" ] && [ "$OLD_SSH_RULES" != "None" ]; then
    for RULE_ID in $OLD_SSH_RULES; do
        aws ec2 revoke-security-group-ingress --group-id "$SG_BASTION" --security-group-rule-ids "$RULE_ID" > /dev/null
    done
fi

# Add exactly the intended SSH source. Never open SSH to 0.0.0.0/0.
aws ec2 authorize-security-group-ingress --group-id "$SG_BASTION" --protocol tcp --port 22 --cidr "$SSH_ALLOWED_CIDR" > /dev/null
# proxy port 3128 only from our two vpcs
aws ec2 authorize-security-group-ingress --group-id $SG_BASTION --protocol tcp --port 3128 --cidr 10.0.0.0/16 > /dev/null 2>&1 || true
aws ec2 authorize-security-group-ingress --group-id $SG_BASTION --protocol tcp --port 3128 --cidr 10.1.0.0/16 > /dev/null 2>&1 || true

SG_PRIV1=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=private1-sg" "Name=vpc-id,Values=$VPC1" --query "SecurityGroups[0].GroupId" --output text)
if [ "$SG_PRIV1" == "None" ]; then
    SG_PRIV1=$(aws ec2 create-security-group --group-name private1-sg --description "private1 sg" --vpc-id $VPC1 --query "GroupId" --output text)
    echo "Private1 SG created: $SG_PRIV1"
else
    echo "Private1 SG already exists: $SG_PRIV1"
fi
aws ec2 authorize-security-group-ingress --group-id $SG_PRIV1 --protocol tcp --port 22 --source-group $SG_BASTION > /dev/null 2>&1 || true

SG_PRIV2=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=private2-sg" "Name=vpc-id,Values=$VPC2" --query "SecurityGroups[0].GroupId" --output text)
if [ "$SG_PRIV2" == "None" ]; then
    SG_PRIV2=$(aws ec2 create-security-group --group-name private2-sg --description "private2 sg" --vpc-id $VPC2 --query "GroupId" --output text)
    echo "Private2 SG created: $SG_PRIV2"
else
    echo "Private2 SG already exists: $SG_PRIV2"
fi
aws ec2 authorize-security-group-ingress --group-id $SG_PRIV2 --protocol tcp --port 22 --cidr 10.0.0.0/16 > /dev/null 2>&1 || true


# ---------- iam role so servers can use s3 ----------
if ! aws iam get-role --role-name ec2-s3-role > /dev/null 2>&1; then
    aws iam create-role --role-name ec2-s3-role --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' > /dev/null
    aws iam attach-role-policy --role-name ec2-s3-role --policy-arn arn:aws:iam::aws:policy/AmazonS3FullAccess
    aws iam create-instance-profile --instance-profile-name ec2-s3-profile > /dev/null
    aws iam add-role-to-instance-profile --instance-profile-name ec2-s3-profile --role-name ec2-s3-role
    echo "IAM role created"
    sleep 15
else
    echo "IAM role already exists"
fi


# ---------- reuse existing devops key pair ----------
if aws ec2 describe-key-pairs --key-names "$KEY_NAME" > /dev/null 2>&1; then
    echo "AWS key pair $KEY_NAME already exists; using local $KEY_FILE"
else
    echo "Importing the public half of the existing devops-key.pem into AWS..."
    aws ec2 import-key-pair --key-name "$KEY_NAME" \
        --public-key-material "fileb://$PUBKEY_FILE" > /dev/null
    echo "Existing devops key imported. No new private key was generated."
fi


# ---------- instances ----------
# Existing EC2 KeyName metadata cannot be renamed. Later in this script we
# migrate the SSH authorized_keys on existing instances to devops-key.pem.
NEW_INSTANCE=0
AMI=$(aws ssm get-parameter --name /aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id --query "Parameter.Value" --output text)
echo "Ubuntu 24.04 AMI selected: $AMI"

# Existing Amazon Linux instances cannot be converted in place. By default,
# stop safely and explain how to replace only the three project instances.
# Set REPLACE_NON_UBUNTU_INSTANCES=1 to terminate/recreate only these tagged
# project instances as Ubuntu. The Controller is never selected here.
ensure_ubuntu_instance() {
    local instance_id="$1" label="$2" image_id image_name
    [ "$instance_id" = "None" ] && return 0
    image_id=$(aws ec2 describe-instances --instance-ids "$instance_id" --query "Reservations[0].Instances[0].ImageId" --output text)
    image_name=$(aws ec2 describe-images --image-ids "$image_id" --query "Images[0].Name" --output text 2>/dev/null || true)
    if [[ "$image_name" == *ubuntu* || "$image_name" == *Ubuntu* ]]; then
        echo "$label is already Ubuntu: $instance_id"
        return 0
    fi
    echo "ERROR: $label ($instance_id) is not Ubuntu (AMI: $image_name)."
    if [ "${REPLACE_NON_UBUNTU_INSTANCES:-0}" != "1" ]; then
        echo "To replace this project instance with Ubuntu 24.04, rerun with:"
        echo "REPLACE_NON_UBUNTU_INSTANCES=1 ./auto.sh"
        echo "Only tagged Bastion/Private-1/Private-2 instances will be replaced; the Controller is not touched."
        return 2
    fi
    echo "Replacing only project instance $label ($instance_id) with Ubuntu 24.04..."
    aws ec2 terminate-instances --instance-ids "$instance_id" >/dev/null
    aws ec2 wait instance-terminated --instance-ids "$instance_id"
    return 1
}

BASTION=$(aws ec2 describe-instances --filters "Name=vpc-id,Values=$VPC1" "Name=tag:Name,Values=bastion" "Name=instance-state-name,Values=pending,running,stopping,stopped" --query "Reservations[0].Instances[0].InstanceId" --output text)
if ensure_ubuntu_instance "$BASTION" "Bastion"; then
    :
else
    status=$?
    [ "$status" -eq 2 ] && exit 1
    BASTION=None
fi
if [ "$BASTION" == "None" ]; then
    BASTION=$(aws ec2 run-instances --image-id $AMI --instance-type t3.micro --key-name $KEY_NAME --subnet-id $PUB1 --security-group-ids $SG_BASTION --iam-instance-profile Name=ec2-s3-profile --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=bastion}]" --query "Instances[0].InstanceId" --output text)
    echo "Bastion launched: $BASTION"
    NEW_INSTANCE=1
else
    echo "Bastion already exists: $BASTION"
    EXISTING_BASTION_KEY=$(aws ec2 describe-instances --instance-ids "$BASTION" --query "Reservations[0].Instances[0].KeyName" --output text)
    if [ "$EXISTING_BASTION_KEY" = "None" ] || [ -z "$EXISTING_BASTION_KEY" ]; then
        echo "ERROR: Existing Bastion $BASTION has no EC2 key pair recorded (KeyName=None)."
        echo "The script cannot prove that $KEY_FILE matches this instance's authorized_keys."
        echo "Recover access using SSM or your existing administrator access, then install the public key derived from devops-key.pem."
        echo "Alternatively, after confirming this is only the disposable project Bastion, rerun with REPLACE_BASTION_WITH_DEVOPS_KEY=1 to replace that Bastion."
        exit 1
    fi
    if [ "$EXISTING_BASTION_KEY" != "$KEY_NAME" ]; then
        LEGACY_KEY_FOUND=0
        for candidate in "$SCRIPT_DIR/$EXISTING_BASTION_KEY.pem" "$HOME/$EXISTING_BASTION_KEY.pem"; do
            if [ -f "$candidate" ]; then
                LEGACY_KEY_FOUND=1
                break
            fi
        done

        if [ "$LEGACY_KEY_FOUND" -eq 0 ]; then
            if [ "${REPLACE_BASTION_WITH_DEVOPS_KEY:-0}" = "1" ]; then
                echo "Existing Bastion uses '$EXISTING_BASTION_KEY' and its private key is unavailable."
                echo "REPLACE_BASTION_WITH_DEVOPS_KEY=1 was set: replacing only the Bastion with a new devops-key instance."
                aws ec2 terminate-instances --instance-ids "$BASTION" > /dev/null
                aws ec2 wait instance-terminated --instance-ids "$BASTION"
                BASTION=$(aws ec2 run-instances --image-id "$AMI" --instance-type t3.micro --key-name "$KEY_NAME" --subnet-id "$PUB1" --security-group-ids "$SG_BASTION" --iam-instance-profile Name=ec2-s3-profile --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=bastion}]" --query "Instances[0].InstanceId" --output text)
                echo "Replacement Bastion launched with key '$KEY_NAME': $BASTION"
                NEW_INSTANCE=1
            else
                echo "ERROR: Existing Bastion uses key '$EXISTING_BASTION_KEY', but its private key was not found."
                echo "The script cannot change an existing instance's EC2 KeyName or safely log in without its old key."
                echo "To replace ONLY this Bastion with devops-key.pem, rerun as:"
                echo "REPLACE_BASTION_WITH_DEVOPS_KEY=1 ./auto.sh"
                echo "This option terminates the existing Bastion instance; it does not terminate the Controller or private instances."
                exit 1
            fi
        fi
    fi
fi

P1=$(aws ec2 describe-instances --filters "Name=vpc-id,Values=$VPC1" "Name=tag:Name,Values=private-1" "Name=instance-state-name,Values=pending,running,stopping,stopped" --query "Reservations[0].Instances[0].InstanceId" --output text)
if ensure_ubuntu_instance "$P1" "Private-1"; then
    :
else
    status=$?
    [ "$status" -eq 2 ] && exit 1
    P1=None
fi
if [ "$P1" == "None" ]; then
    P1=$(aws ec2 run-instances --image-id $AMI --instance-type t3.micro --key-name $KEY_NAME --subnet-id $PRIV1 --security-group-ids $SG_PRIV1 --iam-instance-profile Name=ec2-s3-profile --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=private-1}]" --query "Instances[0].InstanceId" --output text)
    echo "Private-1 launched: $P1"
    NEW_INSTANCE=1
else
    echo "Private-1 already exists: $P1"
    aws ec2 associate-iam-instance-profile --instance-id $P1 --iam-instance-profile Name=ec2-s3-profile > /dev/null 2>&1 || true
fi

P2=$(aws ec2 describe-instances --filters "Name=vpc-id,Values=$VPC2" "Name=tag:Name,Values=private-2" "Name=instance-state-name,Values=pending,running,stopping,stopped" --query "Reservations[0].Instances[0].InstanceId" --output text)
if ensure_ubuntu_instance "$P2" "Private-2"; then
    :
else
    status=$?
    [ "$status" -eq 2 ] && exit 1
    P2=None
fi
if [ "$P2" == "None" ]; then
    P2=$(aws ec2 run-instances --image-id $AMI --instance-type t3.micro --key-name $KEY_NAME --subnet-id $PRIV2 --security-group-ids $SG_PRIV2 --iam-instance-profile Name=ec2-s3-profile --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=private-2}]" --query "Instances[0].InstanceId" --output text)
    echo "Private-2 launched: $P2"
    NEW_INSTANCE=1
else
    echo "Private-2 already exists: $P2"
    aws ec2 associate-iam-instance-profile --instance-id $P2 --iam-instance-profile Name=ec2-s3-profile > /dev/null 2>&1 || true
fi

# start instances if they are stopped
for id in $BASTION $P1 $P2; do
    STATE=$(aws ec2 describe-instances --instance-ids $id --query "Reservations[0].Instances[0].State.Name" --output text)
    if [ "$STATE" == "stopped" ]; then
        aws ec2 start-instances --instance-ids $id > /dev/null
        echo "Started instance $id"
    fi
done

echo "Waiting for instances to start..."
aws ec2 wait instance-running --instance-ids "$BASTION" "$P1" "$P2"
aws ec2 wait instance-status-ok --instance-ids "$BASTION" "$P1" "$P2"

# Ensure the intended security groups are attached even when instances are reused.
# Existing security groups are preserved; the project group is added if missing.
attach_security_group() {
    local instance_id="$1" required_sg="$2"
    local current_sgs
    current_sgs=$(aws ec2 describe-instances --instance-ids "$instance_id" \
        --query "Reservations[0].Instances[0].SecurityGroups[].GroupId" --output text)
    local -a sg_list=()
    local sg found=0
    for sg in $current_sgs; do
        sg_list+=("$sg")
        [ "$sg" = "$required_sg" ] && found=1
    done
    if [ "$found" -eq 0 ]; then
        sg_list+=("$required_sg")
        aws ec2 modify-instance-attribute --instance-id "$instance_id" --groups "${sg_list[@]}"
        echo "Attached $required_sg to $instance_id (existing groups preserved)"
    fi
}
attach_security_group "$BASTION" "$SG_BASTION"
attach_security_group "$P1" "$SG_PRIV1"
attach_security_group "$P2" "$SG_PRIV2"

# fixed public ip for bastion (elastic ip), so it does not change after stop/start
BASTION_IP=$(aws ec2 describe-addresses --filters "Name=instance-id,Values=$BASTION" --query "Addresses[0].PublicIp" --output text)
if [ "$BASTION_IP" == "None" ]; then
    # Reuse a previously allocated, unassociated Bastion EIP when possible.
    ALLOC_B=$(aws ec2 describe-addresses --filters "Name=tag:Name,Values=bastion-eip"         --query "Addresses[?AssociationId==null].AllocationId | [0]" --output text)
    if [ "$ALLOC_B" == "None" ]; then
        ALLOC_B=$(aws ec2 allocate-address --domain vpc --query "AllocationId" --output text)
        aws ec2 create-tags --resources "$ALLOC_B" --tags Key=Name,Value=bastion-eip
    fi
    aws ec2 associate-address --instance-id "$BASTION" --allocation-id "$ALLOC_B" > /dev/null
    BASTION_IP=$(aws ec2 describe-addresses --allocation-ids "$ALLOC_B" --query "Addresses[0].PublicIp" --output text)
    echo "Fixed ip for bastion: $BASTION_IP"
fi
BASTION_PRIV=$(aws ec2 describe-instances --instance-ids $BASTION --query "Reservations[0].Instances[0].PrivateIpAddress" --output text)
P1_IP=$(aws ec2 describe-instances --instance-ids $P1 --query "Reservations[0].Instances[0].PrivateIpAddress" --output text)
P2_IP=$(aws ec2 describe-instances --instance-ids $P2 --query "Reservations[0].Instances[0].PrivateIpAddress" --output text)

# ---------- migrate existing SSH access to the one devops key ----------
# Private instances are migrated first while Bastion still accepts its old key.
find_legacy_key() {
    local name="$1" candidate
    for candidate in "$SCRIPT_DIR/$name.pem" "$HOME/$name.pem"; do
        if [ -f "$candidate" ]; then
            chmod 400 "$candidate"
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

get_instance_key_name() {
    aws ec2 describe-instances --instance-ids "$1" \
        --query "Reservations[0].Instances[0].KeyName" --output text
}

BASTION_OLD_NAME=$(get_instance_key_name "$BASTION")
BASTION_OLD_KEY="$KEY_FILE"
if [ "$BASTION_OLD_NAME" != "$KEY_NAME" ]; then
    BASTION_OLD_KEY=$(find_legacy_key "$BASTION_OLD_NAME") || {
        echo "ERROR: Bastion uses key '$BASTION_OLD_NAME', but $BASTION_OLD_NAME.pem was not found."
        echo "Place the existing old private key beside this script or in $HOME to migrate access safely."
        exit 1
    }
fi

migrate_private_instance() {
    local instance_id="$1" label="$2" ip="$3" old_name old_key old_pub proxy
    old_name=$(get_instance_key_name "$instance_id")
    if [ "$old_name" = "None" ] || [ -z "$old_name" ]; then
        echo "ERROR: $label ($instance_id) has no EC2 key pair recorded (KeyName=None)."
        echo "The script will not guess which private key can access it. Recover it with SSM or existing administrator access first."
        return 1
    fi
    if [ "$old_name" == "$KEY_NAME" ]; then
        echo "$label already uses $KEY_NAME"
        return 0
    fi
    old_key=$(find_legacy_key "$old_name") || {
        echo "ERROR: $label uses key '$old_name', but $old_name.pem was not found."
        exit 1
    }
    old_pub=$(ssh-keygen -y -f "$old_key")
    proxy="ssh -i '$BASTION_OLD_KEY' -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes -W %h:%p ubuntu@$BASTION_IP"
    echo "Migrating $label SSH access from '$old_name' to '$KEY_NAME'..."
    ssh -i "$old_key" -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes \
        -o "ProxyCommand=$proxy" ubuntu@"$ip" \
        "set -e; mkdir -p ~/.ssh; chmod 700 ~/.ssh; touch ~/.ssh/authorized_keys; chmod 600 ~/.ssh/authorized_keys; if ! grep -qxF '$PUBKEY' ~/.ssh/authorized_keys; then printf '%s\n' '$PUBKEY' >> ~/.ssh/authorized_keys; fi"
    # Prove the new key works before removing the old public key.
    ssh -i "$KEY_FILE" -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes \
        -o "ProxyCommand=$proxy" ubuntu@"$ip" "echo '$label new-key login verified'"
    ssh -i "$KEY_FILE" -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes \
        -o "ProxyCommand=$proxy" ubuntu@"$ip" \
        "grep -vF '$old_pub' ~/.ssh/authorized_keys > ~/.ssh/authorized_keys.tmp && mv ~/.ssh/authorized_keys.tmp ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
}

migrate_private_instance "$P1" "Private-1" "$P1_IP"
migrate_private_instance "$P2" "Private-2" "$P2_IP"

if [ "$BASTION_OLD_NAME" != "$KEY_NAME" ]; then
    BASTION_OLD_PUB=$(ssh-keygen -y -f "$BASTION_OLD_KEY")
    echo "Migrating Bastion SSH access from '$BASTION_OLD_NAME' to '$KEY_NAME'..."
    ssh -i "$BASTION_OLD_KEY" -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes \
        ubuntu@"$BASTION_IP" \
        "set -e; mkdir -p ~/.ssh; chmod 700 ~/.ssh; touch ~/.ssh/authorized_keys; chmod 600 ~/.ssh/authorized_keys; if ! grep -qxF '$PUBKEY' ~/.ssh/authorized_keys; then printf '%s\n' '$PUBKEY' >> ~/.ssh/authorized_keys; fi"
    ssh -i "$KEY_FILE" -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes \
        ubuntu@"$BASTION_IP" "echo 'Bastion new-key login verified'"
    ssh -i "$KEY_FILE" -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes \
        ubuntu@"$BASTION_IP" \
        "grep -vF '$BASTION_OLD_PUB' ~/.ssh/authorized_keys > ~/.ssh/authorized_keys.tmp && mv ~/.ssh/authorized_keys.tmp ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
else
    echo "Bastion already uses $KEY_NAME"
fi

# Configure SSH aliases so switching servers is one short command.
mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"
SSH_CONFIG="$HOME/.ssh/config"
touch "$SSH_CONFIG"
chmod 600 "$SSH_CONFIG"
# Replace only this script's managed host entries, preserving other SSH config.
TMP_CONFIG=$(mktemp)
awk '/^# BEGIN AWS VPC AUTOMATION HOSTS$/,/^# END AWS VPC AUTOMATION HOSTS$/{next} {print}' "$SSH_CONFIG" > "$TMP_CONFIG"
cat >> "$TMP_CONFIG" <<EOF

# BEGIN AWS VPC AUTOMATION HOSTS
Host bastion
    HostName $BASTION_IP
    User ubuntu
    IdentityFile $KEY_FILE
    IdentitiesOnly yes
    StrictHostKeyChecking accept-new

Host private1
    HostName $P1_IP
    User ubuntu
    IdentityFile $KEY_FILE
    IdentitiesOnly yes
    ProxyJump bastion
    StrictHostKeyChecking accept-new

Host private2
    HostName $P2_IP
    User ubuntu
    IdentityFile $KEY_FILE
    IdentitiesOnly yes
    ProxyJump bastion
    StrictHostKeyChecking accept-new
# END AWS VPC AUTOMATION HOSTS
EOF
mv "$TMP_CONFIG" "$SSH_CONFIG"

cat > "$HOME/ssh_commands.txt" <<EOF
========== SERVER IPs ==========
Bastion public ip : $BASTION_IP
Bastion private ip: $BASTION_PRIV
Private-1 ip      : $P1_IP
Private-2 ip      : $P2_IP

Switch/login commands (same devops-key.pem for every server):
ssh bastion
ssh private1
ssh private2

SSH key used: $KEY_FILE
SSH config: $SSH_CONFIG
EOF
echo "IP details saved in $HOME/ssh_commands.txt"
echo "SSH shortcuts configured: ssh bastion | ssh private1 | ssh private2"


# ---------- internet for private servers (squid proxy on bastion) ----------
if [ "$NEW_INSTANCE" == "1" ] || [ ! -f "$HOME/.vpc_setup_done" ]; then
    if [ ! -f "$KEY_FILE" ]; then
        echo "Key file $KEY_FILE not found, cannot setup proxy"
        exit 1
    fi

    SSH_OPT=(-i "$KEY_FILE" -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes -o LogLevel=ERROR)
    PROXY="ssh -i '$KEY_FILE' -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes -o LogLevel=ERROR -W %h:%p ubuntu@$BASTION_IP"

    echo "Waiting for ssh on bastion..."
    for i in $(seq 1 20); do
        if ssh "${SSH_OPT[@]}" ubuntu@$BASTION_IP "echo ok" > /dev/null 2>&1; then
            break
        fi
        sleep 10
    done

    echo "Installing squid proxy on bastion..."
    ssh "${SSH_OPT[@]}" ubuntu@$BASTION_IP "sudo apt-get update -y > /dev/null 2>&1 && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y squid > /dev/null 2>&1 && sudo systemctl enable --now squid"

    echo "Waiting for ssh on private servers..."
    for ip in $P1_IP $P2_IP; do
        for i in $(seq 1 20); do
            if ssh "${SSH_OPT[@]}" -o "ProxyCommand=$PROXY" ubuntu@$ip "echo ok" > /dev/null 2>&1; then
                break
            fi
            sleep 10
        done
    done

    echo "Setting proxy on private-1 and private-2..."
    for ip in $P1_IP $P2_IP; do
        ssh "${SSH_OPT[@]}" -o "ProxyCommand=$PROXY" ubuntu@$ip "
            echo 'export http_proxy=http://$BASTION_PRIV:3128' | sudo tee /etc/profile.d/proxy.sh > /dev/null
            echo 'export https_proxy=http://$BASTION_PRIV:3128' | sudo tee -a /etc/profile.d/proxy.sh > /dev/null
            echo 'export no_proxy=169.254.169.254,localhost,127.0.0.1' | sudo tee -a /etc/profile.d/proxy.sh > /dev/null
            echo 'Acquire::http::Proxy "http://$BASTION_PRIV:3128";' | sudo tee /etc/apt/apt.conf.d/90proxy > /dev/null
            echo 'Acquire::https::Proxy "http://$BASTION_PRIV:3128";' | sudo tee -a /etc/apt/apt.conf.d/90proxy > /dev/null
        "
    done

    # test from private-2 (vpc2)
    CODE=$(ssh "${SSH_OPT[@]}" -o "ProxyCommand=$PROXY" ubuntu@$P2_IP "curl -s -m 15 -o /dev/null -w '%{http_code}' -x http://$BASTION_PRIV:3128 https://www.google.com" || true)
    if [ "$CODE" == "200" ]; then
        echo "Internet test from private-2 (vpc2): OK"
    else
        echo "Internet test from private-2 (vpc2): FAILED (got '$CODE')"
    fi
else
    echo "Servers already set up, skipping proxy setup"
fi


# full setup finished, remember it
touch $HOME/.vpc_setup_done


# ---------- output ----------
echo ""
echo "========== DONE =========="
cat $HOME/ssh_commands.txt
echo ""
echo "(these are saved in $HOME/ssh_commands.txt)"
echo "Use: ssh bastion | ssh private1 | ssh private2"
echo "The private key stays on this controller; it is not copied to EC2 instances."
echo ""
echo "========== CHECKED RESOURCES =========="
echo "VPC1 $VPC1 | VPC2 $VPC2"
echo "Subnets: $PUB1 $PRIV1 $PRIV2"
echo "Internet gateway: $IGW | Peering: $PEER"
echo "Route tables: $RT_PUB $RT_PRIV1 $RT_PRIV2"
echo "S3 endpoints: $EP1 $EP2"
echo "Security groups: $SG_BASTION $SG_PRIV1 $SG_PRIV2"
echo "Instances: $BASTION $P1 $P2"
echo ""
echo "After login on private servers:"
echo "curl https://www.google.com        (internet through bastion proxy)"
echo "sudo apt-get install -y git        (package install works)"
echo "aws s3 ls                          (s3 works)"