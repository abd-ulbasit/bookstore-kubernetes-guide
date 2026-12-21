#!/usr/bin/env bash
# Chapter 10.10: cloud foundations under the cluster. Tier A, no cluster.
#
# A moto server (an AWS emulator) runs in a container on a private Docker
# network, and the AWS CLI runs in a second container against it. Nothing here
# reaches a cloud: no account, no credentials, no network path to AWS. The
# script starts no Kubernetes cluster and applies no manifest.
#
# Part 1 builds an organisation tree in moto: an organisation, OUs, five member
# accounts, an SCP and an RCP attached to OUs. It then shows what moto does not
# do: it stores policies and evaluates none of them.
# Part 2 plays the EKS Pod Identity agent against moto: the Pod Identity role in
# the cluster's account assumes a target role in another account, carrying the
# session tags the target's trust policy pins. It then makes calls AWS would
# refuse, to show moto accepting them.
# Part 3 runs an IP plan with Python's ipaddress module for GKE alias ranges,
# AKS Azure CNI Overlay and the AWS VPC CNI, at three cluster sizes, and says
# where each runs out. The VPC CNI numbers come from AWS's eni-max-pods.txt,
# pinned to one commit and checked against its SHA-256 before use.
#
# Both images are pinned by digest. Account ids and e-mail addresses that moto
# generates are replaced in the output by names (PROD-EKS and so on), so that no
# account identifier appears in the recording. Session credentials are never
# printed. The container is read-only, non-root, drops every capability, and
# has a memory limit. The script runs only against containers it creates, and
# removes them and its network on exit.
set +e

# run: read commands from stdin, one per line. Print each as written, run it,
# and print its output through mask(), so account ids and e-mail addresses never
# show. runb does the same for a block that must run as one (a loop).
run() {
  local cmd line
  cmd=$(cat)
  while IFS= read -r line; do
    printf '$ %s\n' "$line"; eval "$line" >"$work/out.txt" 2>&1 </dev/null; mask <"$work/out.txt"
  done <<<"$cmd"
  echo
}
runb() { local cmd; cmd=$(cat); printf '$ %s\n' "$cmd"; eval "$cmd" >"$work/out.txt" 2>&1 </dev/null; mask <"$work/out.txt"; echo; }
fail() { echo "FAIL: $*" >&2; exit 1; }

REPO=$(cd "$(dirname "$0")/../../../.." && pwd)
[ -f "$REPO/full-guide/examples/security-lab/labs/10-10.sh" ] || { echo "not in the repository: $REPO" >&2; exit 2; }
docker info >/dev/null 2>&1 || { echo "docker is not reachable" >&2; exit 2; }
case "${DOCKER_HOST:-}" in ''|unix://*) ;; *) echo "refusing to run: the Docker engine is remote (DOCKER_HOST is set)" >&2; exit 2 ;; esac
case "$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)" in ''|unix://*|npipe://*) ;; *) echo "refusing to run: the Docker context points at a remote engine" >&2; exit 2 ;; esac
command -v python3 >/dev/null 2>&1 || { echo "python3 is not installed" >&2; exit 2; }
if command -v sha256sum >/dev/null 2>&1; then SHA256=(sha256sum); else SHA256=(shasum -a 256); fi

# moto 5.2.7 and AWS CLI 2.44.5: the tags are comments, the digests are the pin.
MOTO_IMG=motoserver/moto@sha256:9d6a02f85c40484818cece7a5f54cb27ca4a5eabcfe395c8da1462dcd4997219   # 5.2.7
AWSCLI=amazon/aws-cli@sha256:ac9e777bb646806860458cb4f10d89301e3208f3c0e8d44dc20fc47af12d0835      # 2.44.5
# AWS's table of max Pods per instance type, at the commit the lab was written against.
ENI_COMMIT=83507011cff98fa6f24441343e3dc2632d9f87a4
ENI_SHA256=a8bc41922bfdf4fbcc2a75ea176082ff8ae0f8e952966f62d0fbce72ec4985cf
ENI_URL="https://raw.githubusercontent.com/aws/amazon-vpc-cni-k8s/$ENI_COMMIT/misc/eni-max-pods.txt"
NET=p10-10-net
MOTO_C=p10-10-moto
MAIL_DOMAIN=example.invalid

work=$(mktemp -d) && cd "$work" || exit 1
: > mask.sed
SAMPLER=
cleanup() {
  [ -n "$SAMPLER" ] && kill "$SAMPLER" 2>/dev/null
  docker rm -f "$MOTO_C" >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT

# Replace what moto generates. Known account ids first (by name), then any other
# twelve-digit number and any e-mail address.
mask() {
  sed -E -f "$work/mask.sed" \
    -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+/EMAIL/g' \
    -e 's/(^|[^0-9])[0-9]{12}([^0-9]|$)/\1ACCOUNT-ID\2/g'
}
mask_add() { printf 's/%s/%s/g\n' "$1" "$2" >> "$work/mask.sed"; }
mask_add 123456789012 MANAGEMENT

# The AWS CLI in a container, aimed at moto. Credentials come from AK, SK and ST
# when set (an assumed session), and are moto's fixed test pair otherwise.
aws() {
  docker run --rm --network "$NET" --read-only --tmpfs /tmp --cap-drop ALL \
    --security-opt no-new-privileges --user 65534:65534 --memory 256m --pids-limit 128 \
    -e HOME=/tmp -e AWS_PAGER= -e AWS_DEFAULT_REGION=us-east-1 \
    -e AWS_ACCESS_KEY_ID="${AK:-test}" -e AWS_SECRET_ACCESS_KEY="${SK:-test}" \
    ${ST:+-e AWS_SESSION_TOKEN="$ST"} \
    "$AWSCLI" --endpoint-url "http://$MOTO_C:5000" "$@"
}
# assume ROLE_ARN SESSION [more assume-role arguments]: keep the new session's
# credentials in AK, SK and ST. Nothing is printed except a failure.
assume() {
  local out
  out=$(aws sts assume-role --role-arn "$1" --role-session-name "$2" "${@:3}" \
    --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text 2>&1) \
    || { echo "assume-role failed: $(echo "$out" | head -2)" >&2; return 1; }
  read -r AK SK ST <<<"$out"; export AK SK ST
}
as_management() { unset AK SK ST; }
acct_id() { aws organizations list-accounts --query "Accounts[?Name=='$1'].Id" --output text; }
lifetime() {
  python3 -I -c 'import sys, datetime as d; e = d.datetime.fromisoformat(sys.argv[1]); print("granted lifetime: about %.1f hours" % ((e - d.datetime.now(d.timezone.utc)).total_seconds() / 3600))' "$1"
}
tree() {  # tree PARENT_ID INDENT
  local name id
  aws organizations list-accounts-for-parent --parent-id "$1" --query 'Accounts[].Name' --output text | tr '\t' '\n' | while read -r name; do [ -n "$name" ] && echo "$2account $name"; done
  aws organizations list-organizational-units-for-parent --parent-id "$1" --query 'OrganizationalUnits[].[Name,Id]' --output text | while read -r name id; do [ -n "$name" ] && { echo "${2}ou $name"; tree "$id" "$2  "; }; done
}

echo '## part 1: an organisation in moto, and what moto does not enforce'

docker pull -q "$MOTO_IMG" >/dev/null 2>&1 || fail "cannot pull the pinned moto image"
docker pull -q "$AWSCLI" >/dev/null 2>&1 || fail "cannot pull the pinned AWS CLI image"
docker network create "$NET" >/dev/null 2>&1 || fail "cannot create the Docker network"

echo '## step 1: start moto, read-only, non-root, no capabilities, 512 MiB, on a private network'
run <<'CMD'
docker run -d --name "$MOTO_C" --network "$NET" --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges --user 65534:65534 --memory 512m --pids-limit 256 "$MOTO_IMG" >/dev/null && echo started
CMD
ready=0
for i in $(seq 1 60); do aws sts get-caller-identity >/dev/null 2>&1 && { ready=1; break; }; sleep 1; done
[ "$ready" = 1 ] || fail "moto did not answer within 60 seconds"
# Sample the moto container's memory every few seconds, for the peak in step 16.
( while :; do docker stats --no-stream --format '{{.MemUsage}}' "$MOTO_C" 2>/dev/null | cut -d/ -f1 >> "$work/mem.log"; sleep 2; done ) >/dev/null 2>&1 &
SAMPLER=$!
run <<'CMD'
docker run --rm --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges --user 65534:65534 -e HOME=/tmp --entrypoint aws "$AWSCLI" --version | cut -d' ' -f1
docker inspect --format 'read-only root: {{.HostConfig.ReadonlyRootfs}}, user: {{.Config.User}}, memory limit: {{.HostConfig.Memory}} bytes' "$MOTO_C"
CMD

echo '## step 2: create the organisation with all features, and turn on the SCP and RCP policy types'
run <<'CMD'
aws organizations create-organization --feature-set ALL --query 'Organization.[FeatureSet,MasterAccountEmail]' --output text
ROOT=$(aws organizations list-roots --query 'Roots[0].Id' --output text)
aws organizations enable-policy-type --root-id "$ROOT" --policy-type SERVICE_CONTROL_POLICY --query 'Root.PolicyTypes[].[Type,Status]' --output text
aws organizations enable-policy-type --root-id "$ROOT" --policy-type RESOURCE_CONTROL_POLICY --query 'Root.PolicyTypes[].[Type,Status]' --output text
CMD
ROOT=$(aws organizations list-roots --query 'Roots[0].Id' --output text)
[ -n "$ROOT" ] || fail "no organisation root"
ORG_ID=$(aws organizations describe-organization --query 'Organization.Id' --output text)

echo '## step 3: five OUs and five member accounts (moto creates an account at once)'
ou() { aws organizations create-organizational-unit --parent-id "$1" --name "$2" --query 'OrganizationalUnit.Id' --output text; }
OU_SEC=$(ou "$ROOT" Security); OU_INFRA=$(ou "$ROOT" Infrastructure); OU_WORK=$(ou "$ROOT" Workloads)
OU_PROD=$(ou "$OU_WORK" Prod); OU_NONPROD=$(ou "$OU_WORK" NonProd)
runb <<'CMD'
for name in log-archive shared-network prod-eks prod-data dev-eks; do
  aws organizations create-account --account-name "$name" --email "${name}@${MAIL_DOMAIN}" --query 'CreateAccountStatus.[AccountName,State,AccountId]' --output text
done
CMD
LOGS=$(acct_id log-archive); NETW=$(acct_id shared-network); PROD_EKS=$(acct_id prod-eks)
PROD_DATA=$(acct_id prod-data); DEV_EKS=$(acct_id dev-eks)
mask_add "$LOGS" LOG-ARCHIVE; mask_add "$NETW" SHARED-NETWORK; mask_add "$PROD_EKS" PROD-EKS
mask_add "$PROD_DATA" PROD-DATA; mask_add "$DEV_EKS" DEV-EKS
for id in "$LOGS" "$NETW" "$PROD_EKS" "$PROD_DATA" "$DEV_EKS"; do [ -n "$id" ] || fail "an account was not created"; done
mv_acct() { aws organizations move-account --account-id "$1" --source-parent-id "$ROOT" --destination-parent-id "$2"; }
mv_acct "$LOGS" "$OU_SEC"; mv_acct "$NETW" "$OU_INFRA"; mv_acct "$PROD_EKS" "$OU_PROD"
mv_acct "$PROD_DATA" "$OU_PROD"; mv_acct "$DEV_EKS" "$OU_NONPROD"

echo '## step 4: the tree, read back from moto'
run <<'CMD'
echo "root"; tree "$ROOT" "  "
CMD

echo '## step 5: an SCP that confines Workloads to two Regions, and an RCP that keeps S3 inside the organisation'
cat >scp-regions.json <<'JSON'
{"Version":"2012-10-17","Statement":[{"Sid":"DenyOutsideApprovedRegions","Effect":"Deny","NotAction":["iam:*","sts:*","organizations:*","route53:*","support:*"],"Resource":"*","Condition":{"StringNotEquals":{"aws:RequestedRegion":["eu-west-1","eu-central-1"]}}}]}
JSON
cat >rcp-perimeter.json <<JSON
{"Version":"2012-10-17","Statement":[{"Sid":"DenyS3OutsideTheOrganisation","Effect":"Deny","Principal":"*","Action":"s3:*","Resource":"*","Condition":{"StringNotEqualsIfExists":{"aws:PrincipalOrgID":"$ORG_ID"},"BoolIfExists":{"aws:PrincipalIsAWSService":"false"}}}]}
JSON
run <<'CMD'
SCP=$(aws organizations create-policy --name approved-regions --description "Workloads stay in eu-west-1 and eu-central-1" --type SERVICE_CONTROL_POLICY --content "$(cat scp-regions.json)" --query 'Policy.PolicySummary.Id' --output text)
RCP=$(aws organizations create-policy --name s3-org-perimeter --description "S3 only for principals of this organisation" --type RESOURCE_CONTROL_POLICY --content "$(cat rcp-perimeter.json)" --query 'Policy.PolicySummary.Id' --output text)
aws organizations attach-policy --policy-id "$SCP" --target-id "$OU_WORK"
aws organizations attach-policy --policy-id "$RCP" --target-id "$OU_PROD"
aws organizations list-policies-for-target --target-id "$OU_WORK" --filter SERVICE_CONTROL_POLICY --query 'Policies[].Name' --output text
aws organizations list-policies-for-target --target-id "$OU_PROD" --filter RESOURCE_CONTROL_POLICY --query 'Policies[].Name' --output text
CMD

echo '## step 6: DELIBERATE: a call the SCP forbids. In AWS the Region condition denies it; moto answers'
assume "arn:aws:iam::$DEV_EKS:role/OrganizationAccountAccessRole" admin-dev
run <<'CMD'
aws sts get-caller-identity --query Arn --output text
aws ec2 describe-vpcs --region us-east-1 --query 'Vpcs[].CidrBlock' --output text
CMD
as_management

echo '## step 7: DELIBERATE: ask moto for the effective policy of an account; it has not implemented the call'
run <<'CMD'
aws organizations describe-effective-policy --policy-type SERVICE_CONTROL_POLICY --target-id "$PROD_EKS" 2>&1 | grep -m1 ERROR | sed 's/: <!doctype.*//'
CMD

echo '## part 2: the Pod Identity chain across two accounts, played against moto'

echo '## step 8: the Pod Identity role in the cluster account and the target role in the data account'
CLUSTER_ARN="arn:aws:eks:us-east-1:$PROD_EKS:cluster/prod-eks"
POD_ROLE="arn:aws:iam::$PROD_EKS:role/bookstore-catalog-pod-identity"
TARGET_ROLE="arn:aws:iam::$PROD_DATA:role/bookstore-data-reader"
cat >pod-trust.json <<'JSON'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"pods.eks.amazonaws.com"},"Action":["sts:AssumeRole","sts:TagSession"]}]}
JSON
cat >pod-permissions.json <<JSON
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["sts:AssumeRole","sts:TagSession"],"Resource":"$TARGET_ROLE"}]}
JSON
cat >target-trust.json <<JSON
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::$PROD_EKS:root"},"Action":["sts:AssumeRole","sts:TagSession"],"Condition":{"StringEquals":{"aws:RequestTag/eks-cluster-arn":"$CLUSTER_ARN","aws:RequestTag/kubernetes-namespace":"bookstore","aws:RequestTag/kubernetes-service-account":"catalog"},"ArnEquals":{"aws:PrincipalARN":"$POD_ROLE"}}}]}
JSON
assume "arn:aws:iam::$PROD_EKS:role/OrganizationAccountAccessRole" admin-eks || fail "no admin session in prod-eks"
run <<'CMD'
aws sts get-caller-identity --query Arn --output text
aws iam create-role --role-name bookstore-catalog-pod-identity --assume-role-policy-document "$(cat pod-trust.json)" --query 'Role.Arn' --output text
aws iam put-role-policy --role-name bookstore-catalog-pod-identity --policy-name assume-the-data-role --policy-document "$(cat pod-permissions.json)"
CMD
as_management
assume "arn:aws:iam::$PROD_DATA:role/OrganizationAccountAccessRole" admin-data || fail "no admin session in prod-data"
run <<'CMD'
aws sts get-caller-identity --query Arn --output text
aws iam create-role --role-name bookstore-data-reader --assume-role-policy-document "$(cat target-trust.json)" --query 'Role.Arn' --output text
aws iam get-role --role-name bookstore-data-reader --query 'Role.AssumeRolePolicyDocument.Statement[0].Condition' --output json
CMD

echo '## step 9: the chain. The agent assumes the Pod Identity role with four of its session tags, then the target role'
TAGS=("Key=eks-cluster-arn,Value=$CLUSTER_ARN" "Key=eks-cluster-name,Value=prod-eks" "Key=kubernetes-namespace,Value=bookstore" "Key=kubernetes-service-account,Value=catalog")
TRANSITIVE=(--transitive-tag-keys eks-cluster-arn eks-cluster-name kubernetes-namespace kubernetes-service-account)
as_management
assume "arn:aws:iam::$PROD_EKS:role/OrganizationAccountAccessRole" admin-eks
run <<'CMD'
printf '%s\n' "${TAGS[@]}"
aws sts assume-role --role-arn "$POD_ROLE" --role-session-name catalog-pod --tags "${TAGS[@]}" "${TRANSITIVE[@]}" --query 'AssumedRoleUser.Arn' --output text
CMD
assume "$POD_ROLE" catalog-pod --tags "${TAGS[@]}" "${TRANSITIVE[@]}" || fail "the Pod Identity role was not assumed"
run <<'CMD'
aws sts assume-role --role-arn "$TARGET_ROLE" --role-session-name catalog-hop --duration-seconds 3600 --tags "${TAGS[@]}" --query 'AssumedRoleUser.Arn' --output text
CMD
assume "$TARGET_ROLE" catalog-hop --duration-seconds 3600 --tags "${TAGS[@]}" || fail "the target role was not assumed"
run <<'CMD'
aws sts get-caller-identity --query Arn --output text
CMD

echo '## step 10: DELIBERATE: the same chain with the wrong namespace tag. The trust policy pins bookstore; moto issues credentials'
as_management
assume "arn:aws:iam::$PROD_EKS:role/OrganizationAccountAccessRole" admin-eks
WRONG_TAGS=("Key=eks-cluster-arn,Value=$CLUSTER_ARN" "Key=kubernetes-namespace,Value=payments" "Key=kubernetes-service-account,Value=catalog")
assume "$POD_ROLE" other-pod --tags "${WRONG_TAGS[@]}"
run <<'CMD'
aws sts assume-role --role-arn "$TARGET_ROLE" --role-session-name wrong-namespace --tags "${WRONG_TAGS[@]}" --query 'AssumedRoleUser.Arn' --output text
echo "${WRONG_TAGS[1]}"
CMD

echo '## step 11: DELIBERATE: skip the Pod Identity role and send no tags. The trust policy pins both; moto accepts the cluster account admin session'
as_management
assume "arn:aws:iam::$PROD_EKS:role/OrganizationAccountAccessRole" admin-eks
run <<'CMD'
aws sts assume-role --role-arn "$TARGET_ROLE" --role-session-name from-admin --query 'AssumedRoleUser.Arn' --output text
CMD

echo '## step 12: DELIBERATE: a chained call that asks for 12 hours. AWS caps a chained session at one hour and fails the call'
assume "$POD_ROLE" catalog-pod --tags "${TAGS[@]}" "${TRANSITIVE[@]}"
run <<'CMD'
EXP=$(aws sts assume-role --role-arn "$TARGET_ROLE" --role-session-name long-hop --duration-seconds 43200 --tags "${TAGS[@]}" --query 'Credentials.Expiration' --output text)
lifetime "$EXP"
CMD

echo '## step 13: DELIBERATE: the external-ID variant, with session tags off. A wrong external ID is accepted too'
cat >extid-trust.json <<JSON
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::$PROD_EKS:root"},"Action":"sts:AssumeRole","Condition":{"StringEquals":{"sts:ExternalId":"us-east-1/$PROD_EKS/prod-eks/bookstore/catalog"},"ArnEquals":{"aws:PrincipalARN":"$POD_ROLE"}}},{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::$PROD_EKS:root"},"Action":"sts:TagSession"}]}
JSON
as_management
assume "arn:aws:iam::$PROD_DATA:role/OrganizationAccountAccessRole" admin-data
aws iam create-role --role-name bookstore-data-reader-extid --assume-role-policy-document "$(cat extid-trust.json)" >/dev/null
as_management
assume "arn:aws:iam::$PROD_EKS:role/OrganizationAccountAccessRole" admin-eks
assume "$POD_ROLE" catalog-pod
run <<'CMD'
aws sts assume-role --role-arn "arn:aws:iam::$PROD_DATA:role/bookstore-data-reader-extid" --role-session-name wrong-extid --external-id not-the-pinned-value --query 'AssumedRoleUser.Arn' --output text
CMD
as_management

echo '## part 3: IP plans for three cluster sizes'

echo '## step 14: fetch AWS'"'"'s max-Pods table at a pinned commit and check its SHA-256 before use'
curl -fsSL --retry 3 -o eni-max-pods.txt "$ENI_URL" || fail "cannot download eni-max-pods.txt"
GOT=$("${SHA256[@]}" eni-max-pods.txt | cut -d' ' -f1)
if [ "$GOT" != "$ENI_SHA256" ]; then rm -f eni-max-pods.txt; fail "eni-max-pods.txt does not match its pinned SHA-256"; fi
run <<'CMD'
echo "$ENI_SHA256  eni-max-pods.txt" | "${SHA256[@]}" -c -
CMD

cat >ipplan.py <<'PY'
import ipaddress, math, sys

# Max Pods per instance type, from the pinned file, checked against the formula
# ENIs x (IPv4 per ENI - 1) + 2. ENIs and IPv4 per ENI are from the EC2
# instance-types page.
table = {}
for line in open(sys.argv[1]):
    if line.strip() and not line.startswith("#"):
        name, pods = line.split()
        table[name] = int(pods)
EC2 = {"m5.large": (3, 10), "m5.xlarge": (4, 15), "m5.2xlarge": (4, 15), "m5.4xlarge": (8, 30)}
print("formula check against the pinned table")
for name, (enis, ips) in EC2.items():
    f = enis * (ips - 1) + 2
    print(f"  {name:11} {enis} ENIs x ({ips} - 1) + 2 = {f:3}  table says {table[name]:3}  {'match' if f == table[name] else 'MISMATCH'}")
    if f != table[name]:
        sys.exit(1)

def pow2_prefix(addresses):
    return 32 - math.ceil(math.log2(addresses))

# GKE (Standard): the per-node Pod block holds at least twice the max Pods, from
# a /28 up. The rule reproduces the documented table.
def gke_block(max_pods):
    return pow2_prefix(max(16, 2 * max_pods))
documented = {8: 28, 16: 27, 32: 26, 64: 25, 110: 24, 128: 24, 256: 23, 512: 22}
assert all(gke_block(p) == pre for p, pre in documented.items()), "GKE rule differs from the documented table"

# AKS Azure CNI Overlay: every node takes a fixed /24 of the Pod CIDR, up to 250 Pods.
AKS_BLOCK, AKS_MAX_PODS = 24, 250

AWS_SUBNET = 20          # one /20 per AZ, three AZs
AWS_RESERVED = 5         # first four and last address of every subnet
aws_usable = 3 * (2 ** (32 - AWS_SUBNET) - AWS_RESERVED)
POD_RANGE = 16           # the planned Pod range for GKE and AKS
WARM_PREFIXES = 1        # WARM_PREFIX_TARGET default

def aws_secondary(pods, itype):
    enis, ips = EC2[itype]
    if pods > table[itype]:
        return None, f"{pods} Pods per node is over the {table[itype]} that {itype} allows"
    need = math.ceil(pods / (ips - 1))
    return pods + need, ""          # every Pod IP plus one primary IP per attached ENI

def aws_prefix(pods, itype, kubelet_max=110):
    enis, ips = EC2[itype]
    if pods > kubelet_max:
        return None, f"{pods} Pods per node is over the kubelet max-Pods of {kubelet_max}"
    prefixes = math.ceil(pods / 16) + WARM_PREFIXES
    attached = math.ceil(prefixes / (ips - 1))
    return prefixes * 16 + attached, ""

sizes = [("small", 10, 30), ("medium", 100, 50), ("large", 1000, 110)]
for label, nodes, pods in sizes:
    print()
    print(f"{label}: {nodes} nodes x {pods} Pods per node = {nodes * pods} Pods")
    rows = []
    blk = gke_block(pods)
    cap = len(list(ipaddress.ip_network(f"10.0.0.0/{POD_RANGE}").subnets(new_prefix=blk)))
    need = nodes * 2 ** (32 - blk)
    rows.append(("GKE alias range", f"/{blk} = {2 ** (32 - blk)}", need, f"/{POD_RANGE} holds {cap} nodes", nodes <= cap, pow2_prefix(need)))
    cap = len(list(ipaddress.ip_network(f"10.0.0.0/{POD_RANGE}").subnets(new_prefix=AKS_BLOCK)))
    need = nodes * 2 ** (32 - AKS_BLOCK)
    ok = nodes <= cap and pods <= AKS_MAX_PODS
    rows.append(("AKS CNI Overlay", f"/{AKS_BLOCK} = {2 ** (32 - AKS_BLOCK)}", need, f"/{POD_RANGE} holds {cap} nodes", ok, pow2_prefix(need)))
    for name, fn, itype in (("VPC CNI, secondary IPs, m5.xlarge", aws_secondary, "m5.xlarge"),
                            ("VPC CNI, prefixes, m5.xlarge", aws_prefix, "m5.xlarge"),
                            ("VPC CNI, secondary IPs, m5.4xlarge", aws_secondary, "m5.4xlarge")):
        per, why = fn(pods, itype)
        if per is None:
            rows.append((name, "-", None, why, False, None))
            continue
        need = nodes * per
        cap = aws_usable // per
        rows.append((name, f"{per}", need, f"3 x /{AWS_SUBNET} holds {cap} nodes", need <= aws_usable, pow2_prefix(need + AWS_RESERVED)))
    for name, per, need, holds, ok, prefix in rows:
        if need is None:
            print(f"  {name:36} cannot run: {holds}")
            continue
        verdict = "fits" if ok else "RUNS OUT"
        if ok:
            tail = ""
        elif name.startswith("VPC CNI"):
            # A VPC subnet cannot be larger than /16, so this is a total, in several subnets.
            tail = f" ({2 ** (32 - prefix)} addresses in all: {2 ** max(0, 16 - prefix)} subnets of /16 at most)"
        else:
            tail = f" (one block of /{prefix} would hold it)"
        print(f"  {name:36} per node {per:>10} | needs {need:>7} | {holds}: {verdict}{tail}")

print()
print("GKE default Pod range /14:", len(list(ipaddress.ip_network("10.0.0.0/14").subnets(new_prefix=24))), "nodes at /24 per node")
print("AKS: 5000 nodes need a Pod CIDR of /%d" % pow2_prefix(5000 * 256))
PY
echo '## step 15: the plan, for 10, 100 and 1000 nodes'
run <<'CMD'
python3 -I ipplan.py eni-max-pods.txt
CMD

echo '## step 16: the footprint, with the lab still running'
cat >peak.py <<'PY'
import re, sys
unit = {"B": 1, "KiB": 1024, "MiB": 1024 ** 2, "GiB": 1024 ** 3}
vals = [float(m.group(1)) * unit[m.group(2)] for m in (re.match(r"\s*([\d.]+)(B|KiB|MiB|GiB)", l) for l in open(sys.argv[1])) if m]
print("moto memory: %d samples, peak %.1f MiB, last %.1f MiB" % (len(vals), max(vals) / 1024 ** 2, vals[-1] / 1024 ** 2))
PY
run <<'CMD'
python3 -I peak.py mem.log
docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}\t{{.PIDs}}' "$MOTO_C"
docker image inspect --format '{{.Size}} bytes on disk' "$MOTO_IMG" "$AWSCLI"
if [ -r /proc/pressure/memory ]; then cat /proc/pressure/memory; else echo "no /proc/pressure/memory on this host"; fi
CMD
echo "## done after $SECONDS seconds: the containers and the network are removed on exit"
