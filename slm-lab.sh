#!/usr/bin/env bash
# Disposable AWS EC2 GPU lab. Does not run any AWS mutation until `up` or `destroy`.
set -euo pipefail

REGION="${SLM_REGION:-ap-south-1}"
INSTANCE_TYPE="${SLM_INSTANCE_TYPE:-g6.2xlarge}"
# Amazon Deep Learning OSS NVIDIA Driver GPU PyTorch 2.14, Ubuntu 26.04,
# Mumbai AMI visible in the 2026-11-28 EC2 launch screen.
AMI_ID="${SLM_AMI_ID:-ami-0cbbaa591f8fadc76}"
KEY_NAME="${SLM_KEY_NAME:-bipin_home_macbook}"
KEY_FILE="${SLM_KEY_FILE:-${HOME}/.ssh/bipin_home_macbook.pem}"
DISK_GIB="${SLM_DISK_GIB:-150}"
SSH_CIDR="${SLM_SSH_CIDR:-}"
MAX_HOURS="${SLM_MAX_HOURS:-4}"
LAB_TAG="personal-slm-gpu-lab-v1"

aws_lab() {
  if [[ -n "${SLM_AWS_PROFILE:-}" ]]; then
    aws --profile "$SLM_AWS_PROFILE" --region "$REGION" "$@"
  else
    aws --region "$REGION" "$@"
  fi
}

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

require_tools() {
  command -v aws >/dev/null || die 'AWS CLI is missing.'
  command -v ssh >/dev/null || die 'SSH client is missing.'
}

instance_ids() {
  aws_lab ec2 describe-instances \
    --filters "Name=tag:SLMLab,Values=$LAB_TAG" \
      'Name=instance-state-name,Values=pending,running,stopping,stopped' \
    --query 'Reservations[].Instances[].InstanceId' --output text
}

one_instance() {
  local ids count
  ids="$(instance_ids)"
  [[ -n "$ids" && "$ids" != None ]] || die 'No active lab instance found.'
  # One instance per account/region is intentional; never guess which one to destroy.
  count="$(wc -w <<< "$ids" | tr -d ' ')"
  [[ "$count" == 1 ]] || die "Found $count lab instances; resolve manually before continuing: $ids"
  printf '%s\n' "$ids"
}

check() {
  require_tools
  printf '\nAWS identity (verify this is YOUR intended AWS account):\n'
  aws_lab sts get-caller-identity --query '{Account:Account,Arn:Arn}' --output table
  printf '\nImage:\n'
  aws_lab ec2 describe-images --owners amazon --image-ids "$AMI_ID" \
    --query 'Images[0].{Name:Name,ImageId:ImageId,RootDevice:RootDeviceName}' --output table
  printf '\nEC2 key pair (name only; private key stays on your Mac):\n'
  aws_lab ec2 describe-key-pairs --key-names "$KEY_NAME" \
    --query 'KeyPairs[0].{Name:KeyName,Id:KeyPairId}' --output table
  printf '\nDefault VPC:\n'
  aws_lab ec2 describe-vpcs --filters 'Name=isDefault,Values=true' \
    --query 'Vpcs[0].VpcId' --output text
  printf '\nExisting lab instance IDs (empty is normal):\n'
  instance_ids
  printf '\nFor an SSH-accessible launch, set SLM_SSH_CIDR to your MAC PUBLIC IP/32.\n'
}

up() {
  require_tools
  local existing account vpc subnet root min_disk ebs_count sg name instance user_data
  existing="$(instance_ids)"
  [[ -z "$existing" || "$existing" == None ]] || die "Lab already exists: $existing. Use status/ssh/destroy."
  [[ "$DISK_GIB" =~ ^[0-9]+$ ]] || die 'SLM_DISK_GIB must be an integer.'
  [[ "$MAX_HOURS" =~ ^[1-9][0-9]*$ ]] || die 'SLM_MAX_HOURS must be a positive integer.'
  [[ "$SSH_CIDR" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/32$ ]] || \
    die 'Set SLM_SSH_CIDR to your Mac public IPv4/32, e.g. 203.0.113.10/32. Never use 0.0.0.0/0.'

  account="$(aws_lab sts get-caller-identity --query Account --output text)"
  [[ "$account" =~ ^[0-9]{12}$ ]] || die 'Could not determine AWS account.'
  printf 'Account: %s | Region: %s | Instance: %s | AMI: %s\n' "$account" "$REGION" "$INSTANCE_TYPE" "$AMI_ID"
  printf 'Auto-terminate after %s hours; EBS root deleted on termination.\n' "$MAX_HOURS"

  aws_lab ec2 describe-key-pairs --key-names "$KEY_NAME" --query 'KeyPairs[0].KeyName' --output text >/dev/null
  root="$(aws_lab ec2 describe-images --owners amazon --image-ids "$AMI_ID" --query 'Images[0].RootDeviceName' --output text)"
  min_disk="$(aws_lab ec2 describe-images --owners amazon --image-ids "$AMI_ID" --query 'Images[0].BlockDeviceMappings[?Ebs].Ebs.VolumeSize' --output text)"
  ebs_count="$(aws_lab ec2 describe-images --owners amazon --image-ids "$AMI_ID" --query 'length(Images[0].BlockDeviceMappings[?Ebs])' --output text)"
  [[ "$root" == /dev/* && "$min_disk" =~ ^[0-9]+$ ]] || die 'Unexpected AMI root device; inspect the AMI manually.'
  [[ "$ebs_count" == 1 ]] || die "AMI has $ebs_count EBS volumes; only a one-volume AMI is supported for guaranteed cleanup."
  (( DISK_GIB >= min_disk )) || die "Disk must be >= AMI root snapshot minimum of $min_disk GiB."

  vpc="$(aws_lab ec2 describe-vpcs --filters 'Name=isDefault,Values=true' --query 'Vpcs[0].VpcId' --output text)"
  [[ "$vpc" == vpc-* ]] || die 'No default VPC. Specify an existing network in a future version; no AWS changes made.'
  subnet="$(aws_lab ec2 describe-subnets --filters "Name=vpc-id,Values=$vpc" "Name=availability-zone,Values=ap-south-1a" \
    --query 'Subnets[?MapPublicIpOnLaunch==`true`] | [0].SubnetId' --output text)"
  [[ "$subnet" == subnet-* ]] || die 'No subnet that assigns public IPv4 automatically; no AWS changes made.'

  name="slm-lab-$(date +%s)-${RANDOM}"
  sg="$(aws_lab ec2 create-security-group \
    --group-name "$name" --description 'Temporary SSH access for personal SLM study lab' \
    --vpc-id "$vpc" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=SLMLab,Value=$LAB_TAG}]" \
    --query GroupId --output text)"

  if ! aws_lab ec2 authorize-security-group-ingress \
    --group-id "$sg" --protocol tcp --port 22 --cidr "$SSH_CIDR" >/dev/null; then
    aws_lab ec2 delete-security-group --group-id "$sg" >/dev/null || true
    die 'Failed to restrict SSH ingress. No EC2 instance launched.'
  fi

  # This safety timer invokes OS shutdown, which the EC2 setting below turns into termination.
  # It only guarantees a timer if cloud-init successfully runs; still use `destroy` when finished.
  user_data="$(printf '#!/bin/bash\nsystemd-run --unit=slm-expiry --on-active=%sh /usr/sbin/shutdown -h now\n' "$MAX_HOURS")"

  if ! instance="$(aws_lab ec2 run-instances \
    --image-id "$AMI_ID" --instance-type "$INSTANCE_TYPE" --count 1 \
    --key-name "$KEY_NAME" --security-group-ids "$sg" \
    --block-device-mappings "DeviceName=$root,Ebs={VolumeSize=$DISK_GIB,VolumeType=gp3,DeleteOnTermination=true,Encrypted=true}" \
    --metadata-options 'HttpTokens=required,HttpEndpoint=enabled' \
    --instance-initiated-shutdown-behavior terminate \
    --user-data "$user_data" \
    --tag-specifications \
      "ResourceType=instance,Tags=[{Key=Name,Value=slm-learning-lab},{Key=SLMLab,Value=$LAB_TAG}]" \
      "ResourceType=volume,Tags=[{Key=SLMLab,Value=$LAB_TAG}]" \
    --query 'Instances[0].InstanceId' --output text)"; then
    aws_lab ec2 delete-security-group --group-id "$sg" >/dev/null || true
    die 'EC2 launch failed. Check GPU quota, subnet capacity, and IAM permissions.'
  fi

  printf 'Launched %s. Waiting for running state...\n' "$instance"
  aws_lab ec2 wait instance-running --instance-ids "$instance"
  status
  printf '\nNext (on your Mac): ./slm-lab.sh ssh\n'
}

status() {
  local instance
  instance="$(one_instance)"
  aws_lab ec2 describe-instances --instance-ids "$instance" \
    --query 'Reservations[0].Instances[0].{Instance:InstanceId,State:State.Name,PublicIP:PublicIpAddress,InstanceType:InstanceType,LaunchTime:LaunchTime}' \
    --output table
}

connect_ssh() {
  local instance ip
  instance="$(one_instance)"
  [[ -f "$KEY_FILE" ]] || die "PEM not found: $KEY_FILE. Keep it on your Mac (not CloudShell)."
  ip="$(aws_lab ec2 describe-instances --instance-ids "$instance" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)"
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die 'No public IPv4; instance may be starting or network configuration needs review.'
  ssh -i "$KEY_FILE" -o IdentitiesOnly=yes "ubuntu@$ip"
}

destroy() {
  local instance sg mapping answer remaining i
  instance="$(one_instance)"
  sg="$(aws_lab ec2 describe-instances --instance-ids "$instance" \
    --query 'Reservations[0].Instances[0].SecurityGroups[0].GroupId' --output text)"
  mapping="$(aws_lab ec2 describe-instances --instance-ids "$instance" \
    --query 'Reservations[0].Instances[0].BlockDeviceMappings[].Ebs.DeleteOnTermination' --output text)"
  [[ "$mapping" == True ]] || die "EBS delete-on-termination not verified ($mapping). Inspect before terminating."
  printf 'Permanently TERMINATE %s in %s and delete its EBS root volume?\n' "$instance" "$REGION"
  printf 'Any uncommitted code, model downloads, SQLite data and local results WILL BE LOST.\n'
  if [[ "${1:-}" != --yes ]]; then
    read -r -p "Type the instance ID to confirm: " answer
    [[ "$answer" == "$instance" ]] || die 'Confirmation mismatch. No changes made.'
  fi
  aws_lab ec2 terminate-instances --instance-ids "$instance" --output table
  printf 'Waiting for instance termination (this may take a few minutes)...\n'
  aws_lab ec2 wait instance-terminated --instance-ids "$instance"

  # Only remove the SG which was actually attached to the tagged lab instance.
  for i in 1 2 3 4 5 6; do
    if aws_lab ec2 delete-security-group --group-id "$sg" >/dev/null 2>&1; then
      printf 'Deleted lab security group %s.\n' "$sg"
      break
    fi
    sleep 3
  done

  remaining="$(aws_lab ec2 describe-volumes \
    --filters "Name=tag:SLMLab,Values=$LAB_TAG" \
    --query 'Volumes[].VolumeId' --output text)"
  if [[ -n "$remaining" && "$remaining" != None ]]; then
    printf 'WARNING: tagged EBS volume(s) still present: %s. Check the EBS console; they may still be deleting.\n' "$remaining"
  else
    printf 'No lab-tagged EBS volumes remain.\n'
  fi
  printf 'Check EC2 Security Groups for %s if its deletion message did not appear.\n' "$sg"
}

cleanup() {
  local active groups group remaining
  active="$(instance_ids)"
  [[ -z "$active" || "$active" == None ]] || die "Lab instance still exists: $active. Destroy it first."
  groups="$(aws_lab ec2 describe-security-groups \
    --filters "Name=tag:SLMLab,Values=$LAB_TAG" \
    --query 'SecurityGroups[].GroupId' --output text)"
  for group in $groups; do
    [[ "$group" == sg-* ]] || continue
    if aws_lab ec2 delete-security-group --group-id "$group" >/dev/null; then
      printf 'Removed unused lab security group %s\n' "$group"
    else
      printf 'Could not remove %s; check whether it is still in use.\n' "$group"
    fi
  done
  remaining="$(aws_lab ec2 describe-volumes --filters "Name=tag:SLMLab,Values=$LAB_TAG" \
    --query 'Volumes[].VolumeId' --output text)"
  [[ -z "$remaining" || "$remaining" == None ]] || \
    printf 'WARNING: tagged EBS volume(s) still exist: %s. Review these in EBS.\n' "$remaining"
}

help_text() {
  printf '%s\n' \
    'Disposable GPU lab in ap-south-1 (Mumbai). Requires AWS CLI and an existing EC2 key pair.' \
    'Commands: check | up | status | ssh | destroy [--yes] | cleanup' \
    '' \
    'First set SLM_SSH_CIDR="YOUR_MAC_PUBLIC_IP/32" (not your CloudShell IP).' \
    'Optional: SLM_AWS_PROFILE, SLM_KEY_NAME, SLM_KEY_FILE, SLM_AMI_ID,' \
    '          SLM_DISK_GIB (default 150), SLM_MAX_HOURS (default 4).' \
    'Do not use `destroy` before saving anything you need outside EC2.'
}

case "${1:-help}" in
  check) check ;;
  up) up ;;
  status) status ;;
  ssh) connect_ssh ;;
  destroy) destroy "${2:-}" ;;
  cleanup) cleanup ;;
  help|-h|--help) help_text ;;
  *) help_text; exit 2 ;;
esac
