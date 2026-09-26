#!/usr/bin/env bash
# Direct Connect: the physical side, step by step with the AWS CLI.
#
# This script is DOCUMENTATION, not automation. It is not run by deploy-pattern.sh and it has
# real-world consequences (ordering a port starts billing; a cross-connect takes days to weeks).
# Every step is guarded by CONFIRM=yes so you cannot run it by accident; read each block, adapt
# the variables, then run the block you need.
#
# What CloudFormation already does for you (layer 20-direct-connect.yaml):
#   - Direct Connect gateway (free, global) and its association with the transit gateway
#   - Route table association/propagation of the resulting transit gateway attachment
#   - optionally: the connection order and the transit VIF (parameters CreateDxConnection, DxConnectionId)
#
# What only you (or your partner) can do:
#   - choose a location and a partner, order the cross-connect with the LOA-CFA
#   - configure BGP on your router with the peer addresses and the MD5 key from the VIF
#   - for hosted connections: accept the connection the partner provisions in your account
#
# Usage examples:
#   ./direct-connect-cli.sh locations
#   CONFIRM=yes LOCATION=EqDC2 BANDWIDTH=1Gbps ./direct-connect-cli.sh order-connection
#   CONNECTION_ID=dxcon-xxxxxxxx ./direct-connect-cli.sh loa
#   CONFIRM=yes CONNECTION_ID=dxcon-xxxxxxxx DXGW_ID=<uuid> ./direct-connect-cli.sh create-transit-vif
set -euo pipefail

PROJECT_NAME="${PROJECT_NAME:-app-patterns}"
ENVIRONMENT="${ENVIRONMENT:-dev}"
REGION_ARGS=()
[[ -n "${AWS_REGION:-}" ]] && REGION_ARGS=(--region "$AWS_REGION")

LOCATION="${LOCATION:-EqDC2}"            # aws directconnect describe-locations
BANDWIDTH="${BANDWIDTH:-1Gbps}"          # dedicated: 1Gbps | 10Gbps | 100Gbps | 400Gbps
CONNECTION_ID="${CONNECTION_ID:-}"       # dxcon-... (or dxlag-... for a LAG)
DXGW_ID="${DXGW_ID:-}"                   # output DirectConnectGatewayId of the 20-direct-connect stack
TGW_ID="${TGW_ID:-}"                     # output TransitGatewayId of the 00-network stack
VLAN="${VLAN:-100}"
ONPREM_ASN="${ONPREM_ASN:-65000}"
MTU="${MTU:-8500}"
ALLOWED_PREFIXES="${ALLOWED_PREFIXES:-10.20.0.0/16}"

require_confirm() {
  if [[ "${CONFIRM:-}" != "yes" ]]; then
    echo "This step has real-world side effects. Re-run with CONFIRM=yes to execute it." >&2
    exit 2
  fi
}

# "10.20.0.0/16,10.21.0.0/16" -> (cidr=10.20.0.0/16 cidr=10.21.0.0/16) for the CLI shorthand syntax
PREFIX_ARGS=()
IFS=',' read -ra CIDRS <<< "$ALLOWED_PREFIXES"
for cidr in "${CIDRS[@]}"; do PREFIX_ARGS+=("cidr=${cidr}"); done

case "${1:-help}" in
  # ---------------------------------------------------------------------------------------------
  # 0. Where can I connect? Pick a location near your data centre or one served by your carrier.
  # ---------------------------------------------------------------------------------------------
  locations)
    aws directconnect describe-locations "${REGION_ARGS[@]}" \
      --query 'locations[].[locationCode,locationName,availablePortSpeeds|join(`,`,@)]' --output table
    ;;

  # ---------------------------------------------------------------------------------------------
  # 1a. Dedicated connection: order a port. Billing per port-hour starts when the port is
  #     "available" or 90 days after the LOA-CFA is issued, whichever comes first.
  #     For 10/100 Gbps add --request-mac-sec to get a MACsec-capable port.
  # ---------------------------------------------------------------------------------------------
  order-connection)
    require_confirm
    aws directconnect create-connection "${REGION_ARGS[@]}" \
      --location "$LOCATION" --bandwidth "$BANDWIDTH" \
      --connection-name "${PROJECT_NAME}-${ENVIRONMENT}-dx-${LOCATION}" \
      --tags key=Project,value="$PROJECT_NAME" key=Environment,value="$ENVIRONMENT" key=Pattern,value=19-hybrid-connectivity
    ;;

  # ---------------------------------------------------------------------------------------------
  # 1b. Link aggregation group (LAG): 2-4 connections at the same location bundled with LACP.
  #     --minimum-links makes the LAG go DOWN when fewer links are up, so BGP fails over cleanly.
  # ---------------------------------------------------------------------------------------------
  order-lag)
    require_confirm
    aws directconnect create-lag "${REGION_ARGS[@]}" \
      --location "$LOCATION" --connections-bandwidth "$BANDWIDTH" --number-of-connections 2 \
      --lag-name "${PROJECT_NAME}-${ENVIRONMENT}-lag-${LOCATION}" --minimum-links 1
    ;;

  # ---------------------------------------------------------------------------------------------
  # 1c. Hosted connection (through an AWS Direct Connect Partner): the partner creates it in your
  #     account; you only accept it. Speeds from 50 Mbps to 25 Gbps, no LOA-CFA on your side.
  # ---------------------------------------------------------------------------------------------
  accept-hosted)
    require_confirm
    aws directconnect confirm-connection "${REGION_ARGS[@]}" --connection-id "$CONNECTION_ID"
    ;;

  # ---------------------------------------------------------------------------------------------
  # 2. Download the Letter of Authorization - Connecting Facility Assignment (LOA-CFA) and send it
  #    to the colocation provider / carrier to patch the cross-connect to the AWS cage.
  # ---------------------------------------------------------------------------------------------
  loa)
    aws directconnect describe-loa "${REGION_ARGS[@]}" --connection-id "$CONNECTION_ID" \
      --query 'loaContent' --output text | base64 --decode > "loa-${CONNECTION_ID}.pdf"
    echo "Written loa-${CONNECTION_ID}.pdf"
    ;;

  # ---------------------------------------------------------------------------------------------
  # 3. Wait for the port. States: ordering -> requested -> pending -> available (light is up).
  # ---------------------------------------------------------------------------------------------
  status)
    aws directconnect describe-connections "${REGION_ARGS[@]}" \
      --query 'connections[].[connectionId,connectionName,connectionState,location,bandwidth,macSecCapable]' --output table
    aws directconnect describe-virtual-interfaces "${REGION_ARGS[@]}" \
      --query 'virtualInterfaces[].[virtualInterfaceId,virtualInterfaceName,virtualInterfaceState,vlan,mtu,bgpPeers[0].bgpStatus]' --output table
    ;;

  # ---------------------------------------------------------------------------------------------
  # 4. Transit virtual interface: VLAN + BGP session towards the Direct Connect gateway. AWS picks
  #    the /30 peer addresses and generates the BGP MD5 key unless you pass them. MTU 8500 for
  #    jumbo frames (the transit gateway supports 8500 too).
  #    (Layer 20 does the same when DxConnectionId is set.)
  # ---------------------------------------------------------------------------------------------
  create-transit-vif)
    require_confirm
    aws directconnect create-transit-virtual-interface "${REGION_ARGS[@]}" \
      --connection-id "$CONNECTION_ID" \
      --new-transit-virtual-interface "virtualInterfaceName=${PROJECT_NAME}-${ENVIRONMENT}-transit-vif,vlan=${VLAN},asn=${ONPREM_ASN},mtu=${MTU},directConnectGatewayId=${DXGW_ID},addressFamily=ipv4"
    ;;

  # ---------------------------------------------------------------------------------------------
  # 5. Router configuration: peer addresses, ASN and MD5 key for your network team.
  # ---------------------------------------------------------------------------------------------
  vif-details)
    aws directconnect describe-virtual-interfaces "${REGION_ARGS[@]}" \
      --query 'virtualInterfaces[?virtualInterfaceType==`transit`].[virtualInterfaceId,vlan,amazonAddress,customerAddress,amazonSideAsn,asn,authKey,bgpPeers[0].bgpStatus]' --output table
    aws directconnect describe-router-configuration "${REGION_ARGS[@]}" \
      --virtual-interface-id "${VIF_ID:?set VIF_ID}" --router-type-identifier "${ROUTER_TYPE:-CiscoSystemsInc-2900SeriesRouters-IOS124}" \
      --query 'customerRouterConfig' --output text
    ;;

  # ---------------------------------------------------------------------------------------------
  # 6. Gateway association (already done by layer 20). Shown for completeness: this is how you
  #    associate a Direct Connect gateway owned by a networking account with a transit gateway,
  #    and how you change the prefixes advertised to on-premises.
  # ---------------------------------------------------------------------------------------------
  associate-tgw)
    require_confirm
    aws directconnect create-direct-connect-gateway-association "${REGION_ARGS[@]}" \
      --direct-connect-gateway-id "$DXGW_ID" --gateway-id "$TGW_ID" \
      --add-allowed-prefixes-to-direct-connect-gateway "${PREFIX_ARGS[@]}"
    ;;
  update-prefixes)
    require_confirm
    ASSOC_ID=$(aws directconnect describe-direct-connect-gateway-associations "${REGION_ARGS[@]}" \
      --direct-connect-gateway-id "$DXGW_ID" --query 'directConnectGatewayAssociations[0].associationId' --output text)
    aws directconnect update-direct-connect-gateway-association "${REGION_ARGS[@]}" \
      --association-id "$ASSOC_ID" \
      --add-allowed-prefixes-to-direct-connect-gateway "${PREFIX_ARGS[@]}"
    ;;

  # ---------------------------------------------------------------------------------------------
  # 7. Verify end to end: BGP up on the VIF, on-premises prefixes propagated in the TGW table.
  # ---------------------------------------------------------------------------------------------
  verify)
    aws directconnect describe-virtual-interfaces "${REGION_ARGS[@]}" \
      --query 'virtualInterfaces[].[virtualInterfaceId,virtualInterfaceState,bgpPeers[].bgpStatus|join(`,`,@)]' --output table
    RT_ID=$(aws cloudformation list-exports "${REGION_ARGS[@]}" \
      --query "Exports[?Name=='${PROJECT_NAME}-${ENVIRONMENT}-TgwHybridRouteTableId'].Value" --output text)
    aws ec2 search-transit-gateway-routes "${REGION_ARGS[@]}" --transit-gateway-route-table-id "$RT_ID" \
      --filters Name=type,Values=propagated \
      --query 'Routes[].[DestinationCidrBlock,TransitGatewayAttachments[0].ResourceType,State]' --output table
    ;;

  help|*)
    sed -n '2,25p' "$0"
    ;;
esac
