# Service control policies (SCPs)

These JSON documents are **not deployed by the CloudFormation layers**: SCPs are attached at the
AWS Organizations level, from the management account, and apply to every principal in the target
accounts or organizational units (including the account root user; they never affect the management
account itself). CloudFormation can create them (`AWS::Organizations::Policy`) only from the
management account, which is not where a security baseline is normally deployed.

| File | What it prevents |
|---|---|
| `deny-leave-organization.json` | A compromised or rogue account admin removing the account from the Organization (and from every SCP). |
| `protect-security-services.json` | Disabling or altering CloudTrail, GuardDuty, AWS Config, Security Hub, Access Analyzer and tampering with the CloudTrail/Config buckets, except from the break-glass role (and a CloudFormation deploy role). |
| `deny-root-user.json` | Any use of the root user beyond MFA management, password change and support/billing. |
| `restrict-regions.json` | Creating resources outside the allowed Regions (global services exempted). Edit the Region list to match the `AllowedRegions` parameter of layer 20. |
| `require-imdsv2.json` | Launching EC2 instances without IMDSv2, or downgrading an instance to IMDSv1. |
| `deny-public-s3.json` | Public bucket/object ACLs, weakening account-level Block Public Access, disabling bucket-level Block Public Access (except break-glass and the Config remediation role). |

Attach them with the CLI from the management account (SCPs must be enabled on the root first):

```bash
aws organizations enable-policy-type --root-id r-xxxx --policy-type SERVICE_CONTROL_POLICY
for f in policies/*.json; do
  name=$(basename "$f" .json)
  aws organizations create-policy --type SERVICE_CONTROL_POLICY --name "$name" \
    --description "app-patterns 20-security-baseline: $name" --content "file://$f"
done
aws organizations list-policies --filter SERVICE_CONTROL_POLICY --query 'Policies[].[Id,Name]' --output table
aws organizations attach-policy --policy-id p-xxxxxxxx --target-id ou-xxxx-workloads   # per policy, per OU
```

Rules of thumb: test on a sandbox OU first (an SCP that denies too much locks out CloudFormation
too), keep the break-glass exception, never attach a Region restriction to the OU that holds your
networking or security tooling without listing the Regions they use, and remember the 5-SCP /
5,120-byte limits per target (merge files if needed).
