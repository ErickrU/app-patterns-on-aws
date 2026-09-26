#!/usr/bin/env bash
# Account-level settings that CloudFormation cannot express (no resource type exists for them).
# Run once per account (and per Region where noted) after deploying the security baseline.
#
#   1. IAM account password policy                      (account-wide)
#   2. S3 Block Public Access at the ACCOUNT level      (account-wide)
#   3. EBS encryption by default with the data CMK      (per Region)
#   4. EC2 serial console access disabled               (per Region)
#   5. Amazon Inspector enabled for EC2, ECR, Lambda    (per Region)
#   6. Root user hygiene check (access keys, MFA)       (account-wide, read-only)
#
# Every write step is guarded: run with CONFIRM=yes to apply. Without it the script only prints
# the current state (safe to run anywhere).
#
# Usage:
#   ./account-hardening.sh                        # audit only
#   CONFIRM=yes ./account-hardening.sh            # apply, all steps
#   CONFIRM=yes STEPS="1 2" ./account-hardening.sh # apply selected steps
#
# Variables: PROJECT_NAME, ENVIRONMENT (to find the data key alias), AWS_REGION, AWS_PROFILE.
set -euo pipefail

PROJECT_NAME="${PROJECT_NAME:-app-patterns}"
ENVIRONMENT="${ENVIRONMENT:-dev}"
STEPS="${STEPS:-1 2 3 4 5 6}"
REGION_ARGS=()
[[ -n "${AWS_REGION:-}" ]] && REGION_ARGS=(--region "$AWS_REGION")
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
apply() { [[ "${CONFIRM:-}" == "yes" ]]; }
step() { [[ " $STEPS " == *" $1 "* ]]; }

echo "Account $ACCOUNT_ID, region ${AWS_REGION:-<default>}, mode: $(apply && echo APPLY || echo AUDIT)"

# ---------------------------------------------------------------------------------------------
# 1. Password policy (CIS 1.8-1.9): 14+ characters, 90-day rotation is no longer recommended by
#    NIST, so no expiry; prevent the last 24 passwords from being reused; users may change their
#    own password. Humans should use IAM Identity Center anyway; this covers the exceptions.
# ---------------------------------------------------------------------------------------------
if step 1; then
  echo "== 1. IAM password policy"
  aws iam get-account-password-policy --query PasswordPolicy --output table 2>/dev/null || echo "   (no custom policy set)"
  if apply; then
    aws iam update-account-password-policy \
      --minimum-password-length 14 \
      --require-symbols --require-numbers --require-uppercase-characters --require-lowercase-characters \
      --allow-users-to-change-password \
      --password-reuse-prevention 24 \
      --no-hard-expiry
    echo "   applied"
  fi
fi

# ---------------------------------------------------------------------------------------------
# 2. S3 Block Public Access for the whole account: no bucket in this account can be public,
#    whatever its own policy or ACL says. (Bucket-level settings in the templates are the
#    second layer; this one catches buckets created by hand.)
# ---------------------------------------------------------------------------------------------
if step 2; then
  echo "== 2. S3 account-level Block Public Access"
  aws s3control get-public-access-block --account-id "$ACCOUNT_ID" --output table 2>/dev/null || echo "   (not configured)"
  if apply; then
    aws s3control put-public-access-block --account-id "$ACCOUNT_ID" \
      --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
    echo "   applied"
  fi
fi

# ---------------------------------------------------------------------------------------------
# 3. EBS encryption by default (per Region): every new volume and snapshot copy is encrypted,
#    with the pattern's data key instead of the AWS-managed key. Existing volumes are unchanged.
# ---------------------------------------------------------------------------------------------
if step 3; then
  echo "== 3. EBS encryption by default"
  aws ec2 get-ebs-encryption-by-default "${REGION_ARGS[@]}" --output table
  aws ec2 get-ebs-default-kms-key-id "${REGION_ARGS[@]}" --output table
  if apply; then
    KEY_ARN=$(aws kms describe-key "${REGION_ARGS[@]}" --key-id "alias/${PROJECT_NAME}-${ENVIRONMENT}-data" \
      --query KeyMetadata.Arn --output text)
    aws ec2 enable-ebs-encryption-by-default "${REGION_ARGS[@]}" >/dev/null
    aws ec2 modify-ebs-default-kms-key-id "${REGION_ARGS[@]}" --kms-key-id "$KEY_ARN" >/dev/null
    echo "   applied with $KEY_ARN"
  fi
fi

# ---------------------------------------------------------------------------------------------
# 4. EC2 serial console: a password-based back door into instances; disable it account-wide
#    per Region unless you actively use it for boot troubleshooting.
# ---------------------------------------------------------------------------------------------
if step 4; then
  echo "== 4. EC2 serial console access"
  aws ec2 get-serial-console-access-status "${REGION_ARGS[@]}" --output table
  if apply; then
    aws ec2 disable-serial-console-access "${REGION_ARGS[@]}" >/dev/null
    echo "   disabled"
  fi
fi

# ---------------------------------------------------------------------------------------------
# 5. Amazon Inspector (per Region): continuous vulnerability scanning of EC2 instances (via SSM
#    agent), ECR images and Lambda functions; findings flow to Security Hub. No CloudFormation
#    resource enables it.
# ---------------------------------------------------------------------------------------------
if step 5; then
  echo "== 5. Amazon Inspector"
  aws inspector2 batch-get-account-status "${REGION_ARGS[@]}" --account-ids "$ACCOUNT_ID" \
    --query 'accounts[0].resourceState' --output table 2>/dev/null || echo "   (not enabled)"
  if apply; then
    aws inspector2 enable "${REGION_ARGS[@]}" --resource-types EC2 ECR LAMBDA LAMBDA_CODE >/dev/null
    echo "   enabled for EC2, ECR, Lambda, Lambda code"
  fi
fi

# ---------------------------------------------------------------------------------------------
# 6. Root user hygiene (read-only): no access keys, MFA (hardware in prod) enabled.
#    The credential report is the authoritative source for CIS 1.4-1.6.
# ---------------------------------------------------------------------------------------------
if step 6; then
  echo "== 6. Root user"
  aws iam get-account-summary --query 'SummaryMap.{RootAccessKeys:AccountAccessKeysPresent,RootMFA:AccountMFAEnabled}' --output table
  aws iam generate-credential-report >/dev/null 2>&1 || true
  sleep 2
  aws iam get-credential-report --query Content --output text 2>/dev/null | base64 --decode | head -2 || echo "   (credential report not ready, retry in a minute)"
  echo "   Expected: AccountAccessKeysPresent=0, AccountMFAEnabled=1. Fix in the console as root; there is no API to delete root keys from another principal."
fi

echo "Done."
