import * as cdk from 'aws-cdk-lib';
import { Construct } from 'constructs';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import * as autoscaling from 'aws-cdk-lib/aws-autoscaling';
import * as ssm from 'aws-cdk-lib/aws-ssm';
import * as iam from 'aws-cdk-lib/aws-iam';

export class VPNVMDeployStack extends cdk.Stack {
  constructor(scope: Construct, id: string, props?: cdk.StackProps) {
    super(scope, id, props);

    const PRIVATE_IP_CIDR = ssm.StringParameter.valueForStringParameter(this, '/vpn-wireguard/PRIVATE_IP_CIDR');
    const PUBLIC_KEY = ssm.StringParameter.valueForStringParameter(this, '/vpn-wireguard/PUBLIC_KEY');

    if (PRIVATE_IP_CIDR == '' || PUBLIC_KEY == '') {
      throw new Error("Required environment variables not set")
    }

    // Handle VPC creation with an escape hatch to prevent recreation
    // Use a custom resource to indicate if we should create the VPC or not
    let vpc: ec2.IVpc;
    
    // Create VPC with a custom escape hatch to prevent recreation
    // Create a new logical ID that's stable across deployments
    const vpcLogicalId = 'VPNVPC';
    vpc = new ec2.Vpc(this, vpcLogicalId, {
      maxAzs: 1,
      ipAddresses: ec2.IpAddresses.cidr('172.32.0.0/16'),
      subnetConfiguration: [
        {
          subnetType: ec2.SubnetType.PUBLIC,
          name: 'public',
          cidrMask: 28,
        },
        {
          cidrMask: 28,
          name: 'private',
          subnetType: ec2.SubnetType.PRIVATE_WITH_EGRESS,
          reserved: true
        }
      ]
    });
    
    // Apply an escape hatch to prevent the VPC from being replaced during updates
    // This marks the VPC as non-replaceable, so CDK will keep the same VPC across deployments
    const cfnVpc = vpc.node.defaultChild as ec2.CfnVPC;
    cfnVpc.cfnOptions.deletionPolicy = cdk.CfnDeletionPolicy.RETAIN;
    cfnVpc.cfnOptions.updateReplacePolicy = cdk.CfnDeletionPolicy.RETAIN;

    // Minimal security group for the VM only allowing access from my own IP
    const vpnSecurityGroup = new ec2.SecurityGroup(this, 'VPNSecurityGroup', {
      vpc,
      description: 'Allow SSH (TCP 22) and VPN for WireGuard (UDP 51820)',
      allowAllOutbound: true   // Can be set to false
    });

    vpnSecurityGroup.addIngressRule(
      ec2.Peer.ipv4(PRIVATE_IP_CIDR),
      ec2.Port.tcp(22),
      'allow ssh access from my IP address');

    vpnSecurityGroup.addIngressRule(
      ec2.Peer.anyIpv4(),
      ec2.Port.udp(51820),
      'allow wireguard vpn access from anywhere (cryptographically secured)');

    // DNAT-forwarded to the torrent peer over wg0 (see the vpn-image repo's
    // wg0.conf.template PostUp). Kept open to the world by update_security_group
    // in src/vpn_toggle/aws_helpers.py, same as the WireGuard rule above.
    vpnSecurityGroup.addIngressRule(
      ec2.Peer.anyIpv4(),
      ec2.Port.tcp(51413),
      'BitTorrent inbound, DNAT-forwarded over wg0 to the torrent peer');

    vpnSecurityGroup.addIngressRule(
      ec2.Peer.anyIpv4(),
      ec2.Port.udp(51413),
      'BitTorrent uTP/DHT inbound, DNAT-forwarded over wg0 to the torrent peer');

    // UDP 41443 (AmneziaWG) is not listed here: the VPN Toggle Lambda opens every port in
    // WORLD_OPEN_PORTS (src/vpn_toggle/aws_helpers.py) each time it starts a region. Adding
    // a rule here that the Lambda has already created would fail the deployment.

    const stack = cdk.Stack.of(this);
    const stack_id = stack.stackId.substring(stack.stackId.lastIndexOf('/') + 1);
    const vpnVMKeyPair = new ec2.CfnKeyPair(this, 'VPNVMKeyPair', {
      keyName: `vpnvm-keypair-${ stack_id }`,
      publicKeyMaterial: PUBLIC_KEY,
    });

    const accountId = process.env.CDK_DEFAULT_ACCOUNT || process.env.accountId || '';
    const central_region = 'eu-west-1';
    // Find the Wireguard AMI I created in various regions    
    const wireguard_ami = ec2.MachineImage.fromSsmParameter('/vpn-wireguard/WIREGUARD_IMAGE')

    // WireGuard config inputs live in SSM in the central region; the AMI's
    // render script fetches them at boot (see vpn-image render-wg0.sh)
    const wireguardParameterNames = [
      '/vpn-wireguard/SERVER_PRIVATE_KEY',
      '/vpn-wireguard/CLIENT_PEERS',
      '/vpn-wireguard/MTU',
      '/vpn-wireguard/AWG_SERVER_CONFIG',
    ];

    const vpnInstanceRole = new iam.Role(this, 'VPNInstanceRole', {
      assumedBy: new iam.ServicePrincipal('ec2.amazonaws.com'),
      managedPolicies: [
        iam.ManagedPolicy.fromAwsManagedPolicyName('AmazonSSMManagedInstanceCore')
      ]
    });

    vpnInstanceRole.addToPolicy(new iam.PolicyStatement({
      actions: ['ssm:GetParameter'],
      resources: wireguardParameterNames.map(
        (name) => `arn:aws:ssm:${central_region}:${accountId}:parameter${name}`),
    }));

    const vpnInstanceProfile = new iam.CfnInstanceProfile(this, 'VPNInstanceProfile', {
      roles: [vpnInstanceRole.roleName],
    });

    const userData = ec2.UserData.forLinux();
    userData.addCommands(
      '# UserData version 2.0.0', // Increment version to force changes
      `SSM_REGION=${central_region} /opt/wireguard/render-wg0.sh`,
      'systemctl enable --now wg-quick@wg0',
      // AmneziaWG is optional and starts last, so a problem with it cannot stop WireGuard.
      // Images built before it was added do not have the script.
      `if [ -x /opt/wireguard/awg0.sh ]; then SSM_REGION=${central_region} /opt/wireguard/awg0.sh start || echo "AmneziaWG did not start" >&2; fi`
    );

    const vpnASG = new autoscaling.AutoScalingGroup(this, 'VPNASG', {
      vpc,
      instanceType: ec2.InstanceType.of(ec2.InstanceClass.C6G, ec2.InstanceSize.LARGE),
      machineImage: wireguard_ami,
      associatePublicIpAddress: true,
      keyPair: ec2.KeyPair.fromKeyPairName(this, 'ImportedVPNVMKeyPair', vpnVMKeyPair.keyName),
      minCapacity: 0,
      maxCapacity: 1,
      securityGroup: vpnSecurityGroup,
      userData: userData,
      role: vpnInstanceRole,
    });
  }
}
