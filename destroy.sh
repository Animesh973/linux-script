#!/usr/bin/env bash

set -Eeuo pipefail

REGION="${AWS_REGION:-ap-southeast-2}"
export AWS_DEFAULT_REGION="$REGION"
MAX_VPC_ATTEMPTS=3
SLEEP_SECONDS=5

log() {
    printf '\n[%s] %s\n' "$(date '+%H:%M:%S')" "$*"
}

warn() {
    printf '\n[WARNING] %s\n' "$*" >&2
}

fail() {
    printf '\n[ERROR] %s\n' "$*" >&2
    exit 1
}

aws_cmd() {
    aws --region "$REGION" "$@"
}

is_empty() {
    [[ -z "${1:-}" || "$1" == "None" || "$1" == "null" ]]
}

log "Starting AWS infrastructure cleanup"
log "Region: $REGION"

command -v aws >/dev/null 2>&1 || fail "AWS CLI is not installed."

aws_cmd sts get-caller-identity >/dev/null 2>&1 \
    || fail "AWS credentials are missing or invalid."

ACCOUNT_ID="$(aws_cmd sts get-caller-identity --query Account --output text)"
log "Using AWS account: $ACCOUNT_ID"

# Only VPCs with these exact Name tags are selected.
VPC1="$(aws_cmd ec2 describe-vpcs \
    --filters "Name=tag:Name,Values=vpc1" \
    --query 'Vpcs[0].VpcId' --output text)"

VPC2="$(aws_cmd ec2 describe-vpcs \
    --filters "Name=tag:Name,Values=vpc2" \
    --query 'Vpcs[0].VpcId' --output text)"

VPCS=()
for VPC in "$VPC1" "$VPC2"; do
    if ! is_empty "$VPC"; then
        VPCS+=("$VPC")
    fi
done

if ((${#VPCS[@]} == 0)); then
    log "No VPCs tagged Name=vpc1 or Name=vpc2 were found."
    exit 0
fi

log "VPCs selected for cleanup: ${VPCS[*]}"

# Wait for a list of instances to terminate before cleaning their networking.
for VPC in "${VPCS[@]}"; do
    log "Finding project EC2 instances in $VPC"

    INSTANCE_IDS="$(aws_cmd ec2 describe-instances \
        --filters "Name=vpc-id,Values=$VPC" \
                  "Name=tag:Name,Values=bastion,private-1,private-2" \
                  "Name=instance-state-name,Values=pending,running,stopping,stopped" \
        --query 'Reservations[].Instances[].InstanceId' --output text)"

    if ! is_empty "$INSTANCE_IDS"; then
        read -r -a IDS <<< "$INSTANCE_IDS"
        log "Terminating instances: ${IDS[*]}"
        aws_cmd ec2 terminate-instances --instance-ids "${IDS[@]}" >/dev/null
        aws_cmd ec2 wait instance-terminated --instance-ids "${IDS[@]}"
        log "Project EC2 instances are terminated in $VPC."
    else
        log "No matching project EC2 instances found in $VPC."
    fi
done

# Delete VPC endpoints and wait until AWS finishes removing them.
for VPC in "${VPCS[@]}"; do
    ENDPOINT_IDS="$(aws_cmd ec2 describe-vpc-endpoints \
        --filters "Name=vpc-id,Values=$VPC" \
        --query 'VpcEndpoints[?State!=`deleted`].VpcEndpointId' --output text)"

    if ! is_empty "$ENDPOINT_IDS"; then
        read -r -a IDS <<< "$ENDPOINT_IDS"
        log "Requesting deletion of VPC endpoints: ${IDS[*]}"
        aws_cmd ec2 delete-vpc-endpoints --vpc-endpoint-ids "${IDS[@]}" || \
            warn "Some VPC endpoint delete requests failed; the wait/check will show what remains."
    fi

    for WAIT_ATTEMPT in $(seq 1 30); do
        REMAINING_ENDPOINTS="$(aws_cmd ec2 describe-vpc-endpoints \
            --filters "Name=vpc-id,Values=$VPC" \
            --query 'VpcEndpoints[?State!=`deleted`].VpcEndpointId' --output text)"
        if is_empty "$REMAINING_ENDPOINTS"; then
            log "VPC endpoints are removed from $VPC."
            break
        fi
        log "Waiting for VPC endpoints to finish deleting in $VPC: $REMAINING_ENDPOINTS"
        sleep 10
    done

    if ! is_empty "${REMAINING_ENDPOINTS:-}"; then
        warn "VPC endpoints are still present in $VPC: $REMAINING_ENDPOINTS"
    fi
done

# Remove peering connections where either side is one of our selected VPCs.
for VPC in "${VPCS[@]}"; do
    for SIDE in requester-vpc-info.vpc-id accepter-vpc-info.vpc-id; do
        PEERING_IDS="$(aws_cmd ec2 describe-vpc-peering-connections \
            --filters "Name=${SIDE},Values=$VPC" \
            --query 'VpcPeeringConnections[?Status.Code!=`deleted`].VpcPeeringConnectionId' \
            --output text)"

        if ! is_empty "$PEERING_IDS"; then
            read -r -a IDS <<< "$PEERING_IDS"
            for PEERING_ID in "${IDS[@]}"; do
                log "Deleting peering connection $PEERING_ID involving $VPC"
                aws_cmd ec2 delete-vpc-peering-connection \
                    --vpc-peering-connection-id "$PEERING_ID" || \
                    warn "Could not delete peering connection $PEERING_ID now."
            done
        fi
    done
done

# Delete NAT gateways and wait for asynchronous deletion to finish before deleting subnets.
for VPC in "${VPCS[@]}"; do
    NAT_IDS="$(aws_cmd ec2 describe-nat-gateways \
        --filter "Name=vpc-id,Values=$VPC" \
        --query 'NatGateways[?State!=`deleted` && State!=`deleting`].NatGatewayId' \
        --output text)"

    if ! is_empty "$NAT_IDS"; then
        read -r -a IDS <<< "$NAT_IDS"
        for NAT_ID in "${IDS[@]}"; do
            log "Requesting deletion of NAT Gateway $NAT_ID in $VPC"
            aws_cmd ec2 delete-nat-gateway --nat-gateway-id "$NAT_ID" || \
                warn "Could not start deletion of NAT Gateway $NAT_ID."
        done
    fi

    for WAIT_ATTEMPT in $(seq 1 40); do
        REMAINING_NATS="$(aws_cmd ec2 describe-nat-gateways \
            --filter "Name=vpc-id,Values=$VPC" \
            --query 'NatGateways[?State!=`deleted`].NatGatewayId' --output text)"
        if is_empty "$REMAINING_NATS"; then
            log "NAT Gateways are deleted from $VPC."
            break
        fi
        log "Waiting for NAT Gateway deletion in $VPC: $REMAINING_NATS"
        sleep 10
    done

    if ! is_empty "${REMAINING_NATS:-}"; then
        warn "NAT Gateways are still present/deleting in $VPC: $REMAINING_NATS"
    fi
done

# Delete egress-only internet gateways attached to the selected VPCs.
for VPC in "${VPCS[@]}"; do
    EIGW_IDS="$(aws_cmd ec2 describe-egress-only-internet-gateways \
        --query "EgressOnlyInternetGateways[?Attachments[?VpcId=='$VPC']].EgressOnlyInternetGatewayId" \
        --output text)"

    if ! is_empty "$EIGW_IDS"; then
        read -r -a IDS <<< "$EIGW_IDS"
        for EIGW_ID in "${IDS[@]}"; do
            log "Deleting egress-only Internet Gateway $EIGW_ID"
            aws_cmd ec2 delete-egress-only-internet-gateway \
                --egress-only-internet-gateway-id "$EIGW_ID" || \
                warn "Could not delete egress-only gateway $EIGW_ID."
        done
    fi
done

# Delete custom security groups created by auto.sh. Do not delete default SGs.
for VPC in "${VPCS[@]}"; do
    for SG_NAME in private1-sg private2-sg bastion-sg; do
        SG_IDS="$(aws_cmd ec2 describe-security-groups \
            --filters "Name=vpc-id,Values=$VPC" "Name=group-name,Values=$SG_NAME" \
            --query 'SecurityGroups[].GroupId' --output text)"

        if ! is_empty "$SG_IDS"; then
            read -r -a IDS <<< "$SG_IDS"
            for SG_ID in "${IDS[@]}"; do
                log "Removing references to project security group $SG_ID"

                # Revoke ingress/egress rules in project SGs that reference this SG.
                for OTHER_SG in "${IDS[@]}"; do
                    [[ "$OTHER_SG" == "$SG_ID" ]] && continue
                    INGRESS="$(aws_cmd ec2 describe-security-groups \
                        --group-ids "$OTHER_SG" \
                        --query "SecurityGroups[0].IpPermissions[?UserIdGroupPairs[?GroupId=='$SG_ID']]" \
                        --output json)"
                    if [[ "$INGRESS" != "[]" ]]; then
                        aws_cmd ec2 revoke-security-group-ingress \
                            --group-id "$OTHER_SG" --ip-permissions "$INGRESS" \
                            >/dev/null 2>&1 || true
                    fi

                    EGRESS="$(aws_cmd ec2 describe-security-groups \
                        --group-ids "$OTHER_SG" \
                        --query "SecurityGroups[0].IpPermissionsEgress[?UserIdGroupPairs[?GroupId=='$SG_ID']]" \
                        --output json)"
                    if [[ "$EGRESS" != "[]" ]]; then
                        aws_cmd ec2 revoke-security-group-egress \
                            --group-id "$OTHER_SG" --ip-permissions "$EGRESS" \
                            >/dev/null 2>&1 || true
                    fi
                done

                aws_cmd ec2 delete-security-group --group-id "$SG_ID" \
                    && log "Deleted security group $SG_ID" \
                    || warn "Security group $SG_ID is still in use or has dependencies."
            done
        fi
    done
done

# Delete subnets first, then every custom route table (including unassociated ones).
# AWS automatically removes the main route table when the VPC itself is deleted.
for VPC in "${VPCS[@]}"; do
    SUBNET_IDS="$(aws_cmd ec2 describe-subnets \
        --filters "Name=vpc-id,Values=$VPC" \
        --query 'Subnets[].SubnetId' --output text)"

    if ! is_empty "$SUBNET_IDS"; then
        read -r -a IDS <<< "$SUBNET_IDS"
        for SUBNET_ID in "${IDS[@]}"; do
            log "Deleting subnet $SUBNET_ID"
            aws_cmd ec2 delete-subnet --subnet-id "$SUBNET_ID" || \
                warn "Could not delete subnet $SUBNET_ID; a resource may still be using it."
        done
    fi

    # Re-check all route tables. Do not filter by associations: a custom route
    # table with zero associations can still prevent DeleteVpc.
    ROUTE_TABLE_IDS="$(aws_cmd ec2 describe-route-tables \
        --filters "Name=vpc-id,Values=$VPC" \
        --query 'RouteTables[].RouteTableId' --output text)"

    if ! is_empty "$ROUTE_TABLE_IDS"; then
        read -r -a RT_IDS <<< "$ROUTE_TABLE_IDS"

        for RT_ID in "${RT_IDS[@]}"; do
            MAIN_ASSOC="$(aws_cmd ec2 describe-route-tables \
                --route-table-ids "$RT_ID" \
                --query 'RouteTables[0].Associations[?Main==`true`].Main | [0]' \
                --output text)"

            if [[ "$MAIN_ASSOC" == "True" || "$MAIN_ASSOC" == "true" ]]; then
                log "Keeping main route table $RT_ID; AWS deletes it with the VPC."
                continue
            fi

            log "Cleaning custom route table $RT_ID"

            ASSOC_IDS="$(aws_cmd ec2 describe-route-tables \
                --route-table-ids "$RT_ID" \
                --query 'RouteTables[0].Associations[?Main!=`true`].RouteTableAssociationId' \
                --output text)"

            if ! is_empty "$ASSOC_IDS"; then
                read -r -a A_IDS <<< "$ASSOC_IDS"
                for ASSOC_ID in "${A_IDS[@]}"; do
                    log "Disassociating route table association $ASSOC_ID"
                    aws_cmd ec2 disassociate-route-table \
                        --association-id "$ASSOC_ID" || \
                        warn "Could not disassociate $ASSOC_ID; route table deletion will be retried."
                done
            fi

            if aws_cmd ec2 delete-route-table --route-table-id "$RT_ID"; then
                log "Deleted custom route table $RT_ID"
            else
                warn "Could not delete custom route table $RT_ID on first attempt."
            fi
        done
    fi

    # Verify that no custom route tables remain before attempting DeleteVpc.
    REMAINING_CUSTOM_RTS=""
    for CHECK_ATTEMPT in $(seq 1 3); do
        ALL_RT_IDS="$(aws_cmd ec2 describe-route-tables \
            --filters "Name=vpc-id,Values=$VPC" \
            --query 'RouteTables[].RouteTableId' --output text)"
        REMAINING_CUSTOM_RTS=""

        if ! is_empty "$ALL_RT_IDS"; then
            read -r -a CHECK_RT_IDS <<< "$ALL_RT_IDS"
            for CHECK_RT_ID in "${CHECK_RT_IDS[@]}"; do
                CHECK_MAIN="$(aws_cmd ec2 describe-route-tables \
                    --route-table-ids "$CHECK_RT_ID" \
                    --query 'RouteTables[0].Associations[?Main==`true`].Main | [0]' \
                    --output text)"
                if [[ "$CHECK_MAIN" != "True" && "$CHECK_MAIN" != "true" ]]; then
                    REMAINING_CUSTOM_RTS+="${CHECK_RT_ID} "
                    aws_cmd ec2 delete-route-table --route-table-id "$CHECK_RT_ID" \
                        >/dev/null 2>&1 || true
                fi
            done
        fi

        [[ -z "$REMAINING_CUSTOM_RTS" ]] && break
        log "Retrying deletion of remaining custom route tables: $REMAINING_CUSTOM_RTS"
        sleep "$SLEEP_SECONDS"
    done

    if [[ -n "$REMAINING_CUSTOM_RTS" ]]; then
        warn "Custom route tables still remain in $VPC: $REMAINING_CUSTOM_RTS"
    else
        log "No custom route tables remain in $VPC."
    fi

    IGW_IDS="$(aws_cmd ec2 describe-internet-gateways \
        --filters "Name=attachment.vpc-id,Values=$VPC" \
        --query 'InternetGateways[].InternetGatewayId' --output text)"

    if ! is_empty "$IGW_IDS"; then
        read -r -a IDS <<< "$IGW_IDS"
        for IGW_ID in "${IDS[@]}"; do
            log "Detaching Internet Gateway $IGW_ID from $VPC"
            aws_cmd ec2 detach-internet-gateway \
                --internet-gateway-id "$IGW_ID" --vpc-id "$VPC" || \
                warn "Could not detach Internet Gateway $IGW_ID."
            aws_cmd ec2 delete-internet-gateway \
                --internet-gateway-id "$IGW_ID" || \
                warn "Could not delete Internet Gateway $IGW_ID."
        done
    fi
done

# Release only the EIP tagged by this project.
EIP_ALLOCATION_IDS="$(aws_cmd ec2 describe-addresses \
    --filters "Name=tag:Name,Values=bastion-eip" \
    --query 'Addresses[].AllocationId' --output text)"

if ! is_empty "$EIP_ALLOCATION_IDS"; then
    read -r -a EIP_IDS <<< "$EIP_ALLOCATION_IDS"
    for EIP_ID in "${EIP_IDS[@]}"; do
        log "Releasing project Elastic IP allocation $EIP_ID"
        aws_cmd ec2 release-address --allocation-id "$EIP_ID" \
            || warn "Could not release Elastic IP $EIP_ID."
    done
fi

# Retry VPC deletion. On each failure, inspect dependencies and retry known safe cleanup.
for VPC in "${VPCS[@]}"; do
    DELETED=false

    for ATTEMPT in $(seq 1 "$MAX_VPC_ATTEMPTS"); do
        log "Deleting VPC $VPC (attempt $ATTEMPT/$MAX_VPC_ATTEMPTS)"

        if aws_cmd ec2 delete-vpc --vpc-id "$VPC"; then
            log "VPC $VPC deleted."
            DELETED=true
            break
        fi

        warn "VPC $VPC still has dependencies. Running another dependency scan."

        # Refresh and remove endpoints that may still be deleting.
        ENDPOINT_IDS="$(aws_cmd ec2 describe-vpc-endpoints \
            --filters "Name=vpc-id,Values=$VPC" \
            --query 'VpcEndpoints[?State!=`deleted`].VpcEndpointId' --output text)"
        if ! is_empty "$ENDPOINT_IDS"; then
            read -r -a IDS <<< "$ENDPOINT_IDS"
            aws_cmd ec2 delete-vpc-endpoints --vpc-endpoint-ids "${IDS[@]}" \
                >/dev/null 2>&1 || true
        fi

        # Refresh and remove peering on either side.
        for SIDE in requester-vpc-info.vpc-id accepter-vpc-info.vpc-id; do
            PEERING_IDS="$(aws_cmd ec2 describe-vpc-peering-connections \
                --filters "Name=${SIDE},Values=$VPC" \
                --query 'VpcPeeringConnections[?Status.Code!=`deleted`].VpcPeeringConnectionId' \
                --output text)"
            if ! is_empty "$PEERING_IDS"; then
                read -r -a IDS <<< "$PEERING_IDS"
                for PEERING_ID in "${IDS[@]}"; do
                    aws_cmd ec2 delete-vpc-peering-connection \
                        --vpc-peering-connection-id "$PEERING_ID" \
                        >/dev/null 2>&1 || true
                done
            fi
        done

        # NAT Gateway deletion is asynchronous; wait for any remaining NATs.
        NAT_IDS="$(aws_cmd ec2 describe-nat-gateways \
            --filter "Name=vpc-id,Values=$VPC" \
            --query 'NatGateways[?State!=`deleted`].NatGatewayId' --output text)"
        if ! is_empty "$NAT_IDS"; then
            warn "NAT Gateway(s) still exist in $VPC: $NAT_IDS"
        fi

        # Re-scan all route tables after a failed VPC deletion. Delete every
        # custom table, including tables that have no subnet association.
        ALL_RT_IDS="$(aws_cmd ec2 describe-route-tables \
            --filters "Name=vpc-id,Values=$VPC" \
            --query 'RouteTables[].RouteTableId' --output text)"
        if ! is_empty "$ALL_RT_IDS"; then
            read -r -a CHECK_RT_IDS <<< "$ALL_RT_IDS"
            for CHECK_RT_ID in "${CHECK_RT_IDS[@]}"; do
                CHECK_MAIN="$(aws_cmd ec2 describe-route-tables \
                    --route-table-ids "$CHECK_RT_ID" \
                    --query 'RouteTables[0].Associations[?Main==`true`].Main | [0]' \
                    --output text)"
                if [[ "$CHECK_MAIN" != "True" && "$CHECK_MAIN" != "true" ]]; then
                    ASSOC_IDS="$(aws_cmd ec2 describe-route-tables \
                        --route-table-ids "$CHECK_RT_ID" \
                        --query 'RouteTables[0].Associations[?Main!=`true`].RouteTableAssociationId' \
                        --output text)"
                    if ! is_empty "$ASSOC_IDS"; then
                        read -r -a A_IDS <<< "$ASSOC_IDS"
                        for ASSOC_ID in "${A_IDS[@]}"; do
                            aws_cmd ec2 disassociate-route-table \
                                --association-id "$ASSOC_ID" \
                                >/dev/null 2>&1 || true
                        done
                    fi
                    aws_cmd ec2 delete-route-table --route-table-id "$CHECK_RT_ID" \
                        >/dev/null 2>&1 || true
                fi
            done
        fi

        # Show remaining ENIs. Requester-managed ENIs must be removed by deleting
        # the AWS service that owns them; do not force-delete managed interfaces.
        ENI_TABLE="$(aws_cmd ec2 describe-network-interfaces \
            --filters "Name=vpc-id,Values=$VPC" \
            --query 'NetworkInterfaces[*].[NetworkInterfaceId,Status,Description,InterfaceType,RequesterManaged,SubnetId]' \
            --output table)"
        if [[ -n "$ENI_TABLE" ]]; then
            warn "Remaining network interfaces in $VPC:"
            printf '%s\n' "$ENI_TABLE"
        fi

        sleep "$SLEEP_SECONDS"
    done

    if [[ "$DELETED" != true ]]; then
        warn "Could not delete VPC $VPC after $MAX_VPC_ATTEMPTS attempts."
        warn "Review the dependency details above. No default security group or main route table was manually deleted."
    fi
done

# Confirm final state.
REMAINING_VPCS=()
for VPC in "${VPCS[@]}"; do
    STATE="$(aws_cmd ec2 describe-vpcs \
        --vpc-ids "$VPC" \
        --query 'Vpcs[0].State' --output text 2>/dev/null || true)"
    if ! is_empty "$STATE"; then
        REMAINING_VPCS+=("$VPC")
    fi
done

rm -f "$HOME/.vpc_setup_done" "$HOME/ssh_commands.txt"

log "Cleanup process finished."
log "The existing devops-key key pair was not deleted."
log "The ec2-s3-role and ec2-s3-profile were left untouched."

if ((${#REMAINING_VPCS[@]} > 0)); then
    warn "Some VPCs still exist: ${REMAINING_VPCS[*]}"
    warn "The script did not force-delete AWS-managed resources or unrelated infrastructure."
    exit 1
fi

log "All selected project VPCs have been deleted successfully."
