
#!/bin/bash

set -e

REGION="${AWS_REGION:-ap-southeast-2}"
export AWS_DEFAULT_REGION="$REGION"

echo "Starting AWS infrastructure deletion..."
echo "Region: $REGION"

# Check AWS CLI
if ! command -v aws >/dev/null 2>&1; then
    echo "ERROR: AWS CLI is not installed."
    exit 1
fi

# Check AWS credentials
if ! aws sts get-caller-identity >/dev/null 2>&1; then
    echo "ERROR: AWS credentials are not configured."
    exit 1
fi

echo "AWS credentials verified."

# Find VPCs created by auto.sh
VPC1=$(aws ec2 describe-vpcs \
    --filters "Name=tag:Name,Values=vpc1" \
    --query "Vpcs[0].VpcId" --output text)

VPC2=$(aws ec2 describe-vpcs \
    --filters "Name=tag:Name,Values=vpc2" \
    --query "Vpcs[0].VpcId" --output text)

# Delete EC2 instances
echo "Deleting EC2 instances..."

INSTANCES=$(aws ec2 describe-instances \
    --filters "Name=tag:Name,Values=bastion,private-1,private-2" \
    "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query "Reservations[].Instances[].InstanceId" --output text)

if [ -n "$INSTANCES" ]; then
    aws ec2 terminate-instances --instance-ids $INSTANCES
    aws ec2 wait instance-terminated --instance-ids $INSTANCES
    echo "EC2 instances deleted."
else
    echo "No EC2 instances found."
fi

# Delete VPC endpoints
echo "Deleting S3 endpoints..."

for VPC in "$VPC1" "$VPC2"; do
    if [ "$VPC" != "None" ] && [ -n "$VPC" ]; then
        ENDPOINTS=$(aws ec2 describe-vpc-endpoints \
            --filters "Name=vpc-id,Values=$VPC" \
            --query "VpcEndpoints[].VpcEndpointId" --output text)

        if [ -n "$ENDPOINTS" ]; then
            aws ec2 delete-vpc-endpoints \
                --vpc-endpoint-ids $ENDPOINTS
        fi
    fi
done

sleep 5

# Delete VPC peering
echo "Deleting VPC peering..."

PEERING=$(aws ec2 describe-vpc-peering-connections \
    --filters "Name=tag:Name,Values=vpc1-vpc2-peering" \
    --query "VpcPeeringConnections[0].VpcPeeringConnectionId" \
    --output text)

if [ "$PEERING" != "None" ] && [ -n "$PEERING" ]; then
    aws ec2 delete-vpc-peering-connection \
        --vpc-peering-connection-id "$PEERING"
fi

# Delete security groups
echo "Deleting security groups..."

for NAME in private1-sg private2-sg bastion-sg; do
    for VPC in "$VPC1" "$VPC2"; do
        if [ "$VPC" != "None" ] && [ -n "$VPC" ]; then
            SG=$(aws ec2 describe-security-groups \
                --filters "Name=group-name,Values=$NAME" \
                "Name=vpc-id,Values=$VPC" \
                --query "SecurityGroups[0].GroupId" --output text)

            if [ "$SG" != "None" ] && [ -n "$SG" ]; then
                aws ec2 delete-security-group --group-id "$SG"
                echo "$NAME deleted."
            fi
        fi
    done
done

# Delete subnets
echo "Deleting subnets..."

for NAME in vpc1-public-subnet vpc1-private-subnet vpc2-private-subnet; do
    SUBNET=$(aws ec2 describe-subnets \
        --filters "Name=tag:Name,Values=$NAME" \
        --query "Subnets[0].SubnetId" --output text)

    if [ "$SUBNET" != "None" ] && [ -n "$SUBNET" ]; then
        aws ec2 delete-subnet --subnet-id "$SUBNET"
        echo "$NAME deleted."
    fi
done

# Delete custom route tables
echo "Deleting route tables..."

for NAME in vpc1-public-rt vpc1-private-rt vpc2-private-rt; do
    ROUTE_TABLE=$(aws ec2 describe-route-tables \
        --filters "Name=tag:Name,Values=$NAME" \
        --query "RouteTables[0].RouteTableId" --output text)

    if [ "$ROUTE_TABLE" != "None" ] && [ -n "$ROUTE_TABLE" ]; then
        aws ec2 delete-route-table --route-table-id "$ROUTE_TABLE"
        echo "$NAME deleted."
    fi
done

# Detach and delete Internet Gateway
echo "Deleting Internet Gateway..."

IGW=$(aws ec2 describe-internet-gateways \
    --filters "Name=tag:Name,Values=vpc1-igw" \
    --query "InternetGateways[0].InternetGatewayId" --output text)

if [ "$IGW" != "None" ] && [ -n "$IGW" ]; then
    IGW_VPC=$(aws ec2 describe-internet-gateways \
        --internet-gateway-ids "$IGW" \
        --query "InternetGateways[0].Attachments[0].VpcId" \
        --output text)

    if [ "$IGW_VPC" != "None" ] && [ -n "$IGW_VPC" ]; then
        aws ec2 detach-internet-gateway \
            --internet-gateway-id "$IGW" \
            --vpc-id "$IGW_VPC"
    fi

    aws ec2 delete-internet-gateway --internet-gateway-id "$IGW"
fi

# Delete VPCs
echo "Deleting VPCs..."

for VPC in "$VPC1" "$VPC2"; do
    if [ "$VPC" != "None" ] && [ -n "$VPC" ]; then
        aws ec2 delete-vpc --vpc-id "$VPC"
        echo "$VPC deleted."
    fi
done

# Release Bastion Elastic IP
echo "Releasing Bastion Elastic IP..."

ALLOC=$(aws ec2 describe-addresses \
    --filters "Name=tag:Name,Values=bastion-eip" \
    --query "Addresses[0].AllocationId" --output text)

if [ "$ALLOC" != "None" ] && [ -n "$ALLOC" ]; then
    aws ec2 release-address --allocation-id "$ALLOC"
fi

# Remove local setup files
rm -f "$HOME/.vpc_setup_done"
rm -f "$HOME/ssh_commands.txt"

echo "=================================="
echo "AWS infrastructure deletion done."
echo "=================================="
echo "The existing devops-key key pair was not deleted."
echo "The ec2-s3-role and ec2-s3-profile were left untouched."
