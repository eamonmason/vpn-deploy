#!/usr/bin/env node
// CDK app used by .github/workflows/deploy.yml.
//
// Builds the same stages the CodePipeline used to deploy (lib/vpn-pipeline-stack.ts),
// without the pipeline itself. Stack names are therefore identical
// (cd-vpn-<region>-VPNVMDeployStack, cd-lambda-VPNLambdaDeployStack), so
// `cdk deploy` updates the existing CloudFormation stacks in place.
// Do not rename the stage ids or the stacks inside them.
import * as cdk from 'aws-cdk-lib';
import { VPNPipelineAppStage } from '../lib/vpn-pipeline-app-stage';
import { VPNPipelineLambdaStage } from '../lib/vpn-pipeline-lambda-stage';

// Keep in step with the regions vpn-image publishes the AMI to.
export const REGIONS = ['eu-west-1', 'us-east-1', 'eu-west-2', 'eu-north-1', 'ap-southeast-2', 'ca-central-1', 'eu-west-3'];
// The Lambda/API stage lived in the pipeline's own region.
export const LAMBDA_REGION = 'eu-west-1';

const app = new cdk.App();
const account = process.env.CDK_DEFAULT_ACCOUNT;

for (const region of REGIONS) {
  const stage = new VPNPipelineAppStage(app, `cd-vpn-${region}`, { env: { account, region } });
  cdk.Tags.of(stage).add('application-name', 'wireguard-vpn');
}

// The Lambda stage builds its layer in Docker, which is slow; the per-region VM
// jobs set VPN_SKIP_LAMBDA=1 so they don't pay for it.
if (!process.env.VPN_SKIP_LAMBDA) {
  const lambdaStage = new VPNPipelineLambdaStage(app, 'cd-lambda', { env: { account, region: LAMBDA_REGION } });
  cdk.Tags.of(lambdaStage).add('application-name', 'wireguard-vpn');
}
