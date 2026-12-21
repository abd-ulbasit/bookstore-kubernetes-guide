"""The bucket and role of emulator/main.tf, without its TLS-only policy, in Pulumi (Python).

Read and reviewed in chapter 10.09, not run: `pulumi preview` needs the AWS
provider plugin, which Pulumi downloads at run time.
"""
import json

import pulumi_aws as aws

bucket = aws.s3.BucketV2("artifacts", bucket="p10-09-artifacts")

aws.s3.BucketVersioningV2(
    "artifacts",
    bucket=bucket.id,
    versioning_configuration={"status": "Enabled"},
)

aws.s3.BucketPublicAccessBlock(
    "artifacts",
    bucket=bucket.id,
    block_public_acls=True,
    block_public_policy=True,
    ignore_public_acls=True,
    restrict_public_buckets=True,
)

role = aws.iam.Role(
    "reader",
    name="p10-09-artifact-reader",
    assume_role_policy=json.dumps({
        "Version": "2012-10-17",
        "Statement": [{
            "Effect": "Allow",
            "Action": "sts:AssumeRole",
            "Principal": {"Service": "ec2.amazonaws.com"},
        }],
    }),
)

aws.iam.RolePolicy(
    "read",
    name="read-artifacts",
    role=role.id,
    policy=bucket.arn.apply(lambda arn: json.dumps({
        "Version": "2012-10-17",
        "Statement": [{"Effect": "Allow", "Action": "s3:GetObject", "Resource": f"{arn}/*"}],
    })),
)
