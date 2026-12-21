// The same bucket and role as emulator/main.tf, in AWS CDK (JavaScript).
// `cdk synth` turns it into a CloudFormation template without touching AWS:
// the account and region are fixed here, so no credentials are looked up.
const { App, Stack } = require('aws-cdk-lib');
const s3 = require('aws-cdk-lib/aws-s3');
const iam = require('aws-cdk-lib/aws-iam');

class ArtifactsStack extends Stack {
  constructor(scope, id, props) {
    super(scope, id, props);
    const bucket = new s3.Bucket(this, 'Artifacts', {
      bucketName: 'p10-09-artifacts',
      versioned: true,
      blockPublicAccess: s3.BlockPublicAccess.BLOCK_ALL,
      enforceSSL: true,
    });
    const role = new iam.Role(this, 'Reader', {
      roleName: 'p10-09-artifact-reader',
      assumedBy: new iam.ServicePrincipal('ec2.amazonaws.com'),
    });
    bucket.grantRead(role);
  }
}

new ArtifactsStack(new App(), 'artifacts', {
  env: { account: '123456789012', region: 'us-east-1' },
});
