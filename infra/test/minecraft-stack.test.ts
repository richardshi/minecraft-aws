import * as cdk from 'aws-cdk-lib/core';
import { Template, Match } from 'aws-cdk-lib/assertions';
import { MinecraftStack, WAKE_TARGET_TAG_KEY, WAKE_LINK_TOKEN_PARAMETER } from '../lib/minecraft-stack';
import { ServerConfig, defaultConfig } from '../config/server-config';

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

function makeStack(overrides: Partial<ServerConfig> = {}): Template {
  const app = new cdk.App();
  const config: ServerConfig = { ...defaultConfig, ...overrides };
  const stack = new MinecraftStack(app, 'TestStack', {
    env: { account: '123456789012', region: 'us-west-2' },
    serverConfig: config,
  });
  return Template.fromStack(stack);
}

describe('Server Config', () => {
  test('keeps minecraftEulaAccepted disabled by default in the repository config', () => {
    expect(defaultConfig.minecraftEulaAccepted).toBe(false);
  });
});

// ---------------------------------------------------------------------------
// Task 2 - VPC and Security Group
// ---------------------------------------------------------------------------

describe('Security Group', () => {
  let template: Template;
  beforeAll(() => { template = makeStack(); });

  test('has exactly one inbound rule on the configured Minecraft port', () => {
    template.hasResourceProperties('AWS::EC2::SecurityGroup', {
      SecurityGroupIngress: Match.arrayWith([
        Match.objectLike({
          IpProtocol: 'tcp',
          FromPort: defaultConfig.minecraftPort,
          ToPort: defaultConfig.minecraftPort,
          CidrIp: '0.0.0.0/0',
        }),
      ]),
    });

    // Confirm the ingress array has exactly one rule
    const sgs = template.findResources('AWS::EC2::SecurityGroup', {
      Properties: Match.objectLike({
        SecurityGroupIngress: Match.anyValue(),
      }),
    });
    // There should be exactly one security group with ingress rules (the Minecraft SG)
    const sgKeys = Object.keys(sgs);
    const minecraftSg = sgKeys.find(k => {
      const ingress = sgs[k].Properties.SecurityGroupIngress;
      return Array.isArray(ingress) && ingress.length === 1 &&
        ingress[0].FromPort === defaultConfig.minecraftPort;
    });
    expect(minecraftSg).toBeDefined();
    const ingressRules = sgs[minecraftSg!].Properties.SecurityGroupIngress;
    expect(ingressRules).toHaveLength(1);
  });

  test('has no inbound rule for SSH (port 22)', () => {
    // Find all security groups and assert none have a port-22 ingress rule
    const allSgs = template.findResources('AWS::EC2::SecurityGroup');
    for (const sg of Object.values(allSgs)) {
      const ingress: Array<{ FromPort?: number; ToPort?: number }> =
        sg.Properties.SecurityGroupIngress ?? [];
      const sshRule = ingress.find(r => r.FromPort === 22 || r.ToPort === 22);
      expect(sshRule).toBeUndefined();
    }
  });

  test('allows all outbound traffic', () => {
    template.hasResourceProperties('AWS::EC2::SecurityGroup', {
      SecurityGroupEgress: Match.arrayWith([
        Match.objectLike({ IpProtocol: '-1', CidrIp: '0.0.0.0/0' }),
      ]),
    });
  });
});

describe('VPC', () => {
  let template: Template;
  beforeAll(() => { template = makeStack(); });

  test('has no NAT gateways', () => {
    template.resourceCountIs('AWS::EC2::NatGateway', 0);
  });

  test('has at least one public subnet', () => {
    // Public subnets are indicated by MapPublicIpOnLaunch or RouteTable with an IGW route
    template.resourceCountIs('AWS::EC2::InternetGateway', 1);
  });
});

// ---------------------------------------------------------------------------
// Task 3 - IAM Role
// ---------------------------------------------------------------------------

describe('IAM Role', () => {
  let template: Template;
  beforeAll(() => { template = makeStack(); });

  test('has AmazonSSMManagedInstanceCore managed policy attached', () => {
    // ManagedPolicyArns uses Fn::Join in synthesised CF, so match the policy
    // name within the serialised representation using objectLike.
    template.hasResourceProperties('AWS::IAM::Role', {
      ManagedPolicyArns: Match.arrayWith([
        Match.objectLike({
          'Fn::Join': Match.arrayWith([
            Match.arrayWith([
              Match.stringLikeRegexp('AmazonSSMManagedInstanceCore'),
            ]),
          ]),
        }),
      ]),
    });
  });

  test('has no wildcard Action (including suffix wildcards like s3:Get*) in any inline policy', () => {
    const policies = template.findResources('AWS::IAM::Policy');
    for (const policy of Object.values(policies)) {
      const statements: Array<{ Action: string | string[] }> =
        policy.Properties.PolicyDocument?.Statement ?? [];
      for (const stmt of statements) {
        const actions = Array.isArray(stmt.Action) ? stmt.Action : [stmt.Action];
        for (const action of actions) {
          if (typeof action === 'string') {
            expect(action).not.toContain('*');
          }
        }
      }
    }
  });

  test('has no EC2 attachment or start/stop actions', () => {
    // Idle shutdown stops the instance from inside the OS (systemctl
    // poweroff), and DNS wake runs in a separate Lambda - the instance role
    // itself never gets EC2 control-plane actions.
    const policies = template.findResources('AWS::IAM::Policy');
    const attachmentActions = [
      'ec2:AttachVolume',
      'ec2:DetachVolume',
      'ec2:StartInstances',
      'ec2:StopInstances',
    ];
    for (const policy of Object.values(policies)) {
      const roles: unknown[] = policy.Properties.Roles ?? [];
      const appliesToInstanceRole = roles.some(role => JSON.stringify(role).includes('MinecraftInstanceRole'));
      if (!appliesToInstanceRole) {
        continue;
      }
      const statements: Array<{ Action: string | string[] }> =
        policy.Properties.PolicyDocument?.Statement ?? [];
      for (const stmt of statements) {
        const actions = Array.isArray(stmt.Action) ? stmt.Action : [stmt.Action];
        for (const action of actions) {
          expect(attachmentActions).not.toContain(action);
        }
      }
    }
  });

  test('S3 actions are scoped to the backup bucket ARN (not wildcard resource)', () => {
    const policies = template.findResources('AWS::IAM::Policy');
    let foundS3Statement = false;
    for (const policy of Object.values(policies)) {
      const statements: Array<{ Action: string | string[]; Resource: unknown }> =
        policy.Properties.PolicyDocument?.Statement ?? [];
      for (const stmt of statements) {
        const actions = Array.isArray(stmt.Action) ? stmt.Action : [stmt.Action];
        const hasS3Put = actions.some(a => typeof a === 'string' && a === 's3:PutObject');
        if (hasS3Put) {
          foundS3Statement = true;
          // Resource must not be a plain '*'
          const resources = Array.isArray(stmt.Resource) ? stmt.Resource : [stmt.Resource];
          for (const res of resources) {
            expect(res).not.toBe('*');
          }
        }
      }
    }
    expect(foundS3Statement).toBe(true);
  });
});

// ---------------------------------------------------------------------------
// Task 4 - EBS Volume and S3 Bucket
// ---------------------------------------------------------------------------

describe('EBS Volume', () => {
  let template: Template;
  beforeAll(() => { template = makeStack(); });

  test('is encrypted', () => {
    template.hasResourceProperties('AWS::EC2::Volume', {
      Encrypted: true,
    });
  });

  test('has DeletionPolicy Retain', () => {
    const volumes = template.findResources('AWS::EC2::Volume');
    for (const vol of Object.values(volumes)) {
      expect(vol.DeletionPolicy).toBe('Retain');
    }
  });

  test('has volumeType gp3', () => {
    template.hasResourceProperties('AWS::EC2::Volume', {
      VolumeType: 'gp3',
    });
  });

  test('has the configured size', () => {
    template.hasResourceProperties('AWS::EC2::Volume', {
      Size: defaultConfig.ebsVolumeSizeGb,
    });
  });
});

describe('S3 Backup Bucket', () => {
  let template: Template;
  beforeAll(() => { template = makeStack(); });

  test('blocks all public access', () => {
    template.hasResourceProperties('AWS::S3::Bucket', {
      PublicAccessBlockConfiguration: {
        BlockPublicAcls: true,
        BlockPublicPolicy: true,
        IgnorePublicAcls: true,
        RestrictPublicBuckets: true,
      },
    });
  });

  test('has DeletionPolicy Retain', () => {
    const buckets = template.findResources('AWS::S3::Bucket');
    for (const bucket of Object.values(buckets)) {
      expect(bucket.DeletionPolicy).toBe('Retain');
    }
  });

  test('uses SSE-S3 encryption', () => {
    template.hasResourceProperties('AWS::S3::Bucket', {
      BucketEncryption: {
        ServerSideEncryptionConfiguration: Match.arrayWith([
          Match.objectLike({
            ServerSideEncryptionByDefault: {
              SSEAlgorithm: 'AES256',
            },
          }),
        ]),
      },
    });
  });

  test('has a bucket policy enforcing HTTPS only', () => {
    template.hasResourceProperties('AWS::S3::BucketPolicy', {
      PolicyDocument: Match.objectLike({
        Statement: Match.arrayWith([
          Match.objectLike({
            Effect: 'Deny',
            Condition: Match.objectLike({
              Bool: { 'aws:SecureTransport': 'false' },
            }),
          }),
        ]),
      }),
    });
  });

  test('does not have AutoDeleteObjects lambda', () => {
    // AutoDeleteObjects creates a custom resource with a specific logical ID pattern.
    // Verify no such resource exists.
    const customResources = template.findResources('Custom::S3AutoDeleteObjects');
    expect(Object.keys(customResources)).toHaveLength(0);
  });
});

// ---------------------------------------------------------------------------
// Task 5 - CDK Asset
// ---------------------------------------------------------------------------

describe('Bootstrap Asset', () => {
  let template: Template;
  beforeAll(() => { template = makeStack(); });

  test('instance role has s3:GetObject scoped to the bootstrap asset object key only', () => {
    const policies = template.findResources('AWS::IAM::Policy');
    let assetStatement: { Action: unknown; Effect: string; Resource: unknown } | undefined;
    for (const policy of Object.values(policies)) {
      const statements: Array<{ Action: unknown; Effect: string; Resource: unknown; Sid?: string }> =
        policy.Properties.PolicyDocument?.Statement ?? [];
      for (const stmt of statements) {
        if (stmt.Sid === 'MinecraftBootstrapAssetAccess') {
          assetStatement = stmt;
        }
      }
    }

    expect(assetStatement).toBeDefined();
    expect(assetStatement!.Effect).toBe('Allow');
    // Exactly s3:GetObject - not GetObject*, not a list of actions.
    expect(assetStatement!.Action).toBe('s3:GetObject');

    // Resource must resolve to a single object key ARN (ends in ".zip"), never
    // the bare bucket ARN or a "/*" wildcard - otherwise the instance could
    // read every asset in the shared CDK bootstrap-assets bucket.
    const resourceJson = JSON.stringify(assetStatement!.Resource);
    expect(resourceJson).toMatch(/\.zip"/);
    expect(resourceJson).not.toMatch(/\/\*"/);
  });
});

// ---------------------------------------------------------------------------
// Task 10 - CloudWatch Log Groups, Alarms, Budget
// ---------------------------------------------------------------------------

describe('CloudWatch Log Groups', () => {
  let template: Template;
  beforeAll(() => { template = makeStack(); });

  test('creates /minecraft/server log group with 30-day retention', () => {
    template.hasResourceProperties('AWS::Logs::LogGroup', {
      LogGroupName: '/minecraft/server',
      RetentionInDays: 30,
    });
  });

  test('creates /minecraft/backup log group with 30-day retention', () => {
    template.hasResourceProperties('AWS::Logs::LogGroup', {
      LogGroupName: '/minecraft/backup',
      RetentionInDays: 30,
    });
  });
});

describe('CloudWatch Alarms', () => {
  let template: Template;
  beforeAll(() => { template = makeStack(); });

  test('creates BackupFailure alarm with threshold >= 1', () => {
    template.hasResourceProperties('AWS::CloudWatch::Alarm', {
      AlarmName: 'MinecraftBackupFailure',
      Threshold: 1,
      ComparisonOperator: 'GreaterThanOrEqualToThreshold',
      TreatMissingData: 'notBreaching',
    });
  });

  test('upgrade alarm watches UPGRADE_FAILED and UPGRADE_BLOCKED in /minecraft/upgrade', () => {
    template.hasResourceProperties('AWS::Logs::LogGroup', { LogGroupName: '/minecraft/upgrade' });
    template.hasResourceProperties('AWS::Logs::MetricFilter', {
      FilterPattern: '?"UPGRADE_FAILED" ?"UPGRADE_BLOCKED"',
      LogGroupName: { Ref: Match.stringLikeRegexp('^MinecraftUpgradeLogGroup') },
    });
    template.hasResourceProperties('AWS::CloudWatch::Alarm', {
      AlarmName: 'MinecraftUpgradeFailure',
      Threshold: 1,
    });
  });

  test('backup and upgrade alarms email the SSM-held address', () => {
    for (const AlarmName of ['MinecraftBackupFailure', 'MinecraftUpgradeFailure']) {
      template.hasResourceProperties('AWS::CloudWatch::Alarm', {
        AlarmName,
        AlarmActions: [{ Ref: Match.stringLikeRegexp('^MinecraftAlertTopic') }],
      });
    }
    template.hasResourceProperties('AWS::SNS::Subscription', {
      Protocol: 'email',
      Endpoint: '{{resolve:ssm:/minecraft/budget-alert-email}}',
    });
  });

  test('creates CPU high alarm with threshold 90', () => {
    template.hasResourceProperties('AWS::CloudWatch::Alarm', {
      AlarmName: 'MinecraftCpuHigh',
      Threshold: 90,
      ComparisonOperator: 'GreaterThanThreshold',
      EvaluationPeriods: 3,
    });
  });
});

describe('Budget', () => {
  let template: Template;
  beforeAll(() => { template = makeStack(); });

  test('creates a monthly cost budget with the configured threshold', () => {
    template.hasResourceProperties('AWS::Budgets::Budget', {
      Budget: Match.objectLike({
        BudgetType: 'COST',
        TimeUnit: 'MONTHLY',
        BudgetLimit: Match.objectLike({
          Amount: defaultConfig.monthlyBudgetUsd,
          Unit: 'USD',
        }),
      }),
    });
  });

  test('subscriber address resolves from SSM via a dynamic reference, not a literal value', () => {
    template.hasResourceProperties('AWS::Budgets::Budget', {
      NotificationsWithSubscribers: Match.arrayWith([
        Match.objectLike({
          Subscribers: Match.arrayWith([
            Match.objectLike({
              SubscriptionType: 'EMAIL',
              Address: '{{resolve:ssm:/minecraft/budget-alert-email}}',
            }),
          ]),
        }),
      ]),
    });
  });

  test('every subscriber (80% and 100% thresholds) uses the same dynamic reference - none is a literal address', () => {
    const budgets = template.findResources('AWS::Budgets::Budget');
    const budgetKeys = Object.keys(budgets);
    expect(budgetKeys).toHaveLength(1);

    const notifications: Array<{ Subscribers: Array<{ SubscriptionType: string; Address: string }> }> =
      budgets[budgetKeys[0]].Properties.NotificationsWithSubscribers;

    // Both the 80% and 100% notification blocks must be present...
    expect(notifications).toHaveLength(2);

    // ...and every single subscriber across both must be the dynamic
    // reference - never a literal string (e.g. a hardcoded/placeholder email).
    const allAddresses = notifications.flatMap(n => n.Subscribers.map(s => s.Address));
    expect(allAddresses.length).toBeGreaterThan(0);
    for (const address of allAddresses) {
      expect(address).toBe('{{resolve:ssm:/minecraft/budget-alert-email}}');
    }
  });

  test('subscriber address does not change across different serverConfig overrides', () => {
    // The email is sourced from SSM, not from ServerConfig, so it must be
    // identical regardless of what config values are passed in.
    const overriddenTemplate = makeStack({ monthlyBudgetUsd: 999 });
    const budgets = overriddenTemplate.findResources('AWS::Budgets::Budget');
    const budgetKey = Object.keys(budgets)[0];
    const notifications: Array<{ Subscribers: Array<{ Address: string }> }> =
      budgets[budgetKey].Properties.NotificationsWithSubscribers;

    for (const notification of notifications) {
      for (const subscriber of notification.Subscribers) {
        expect(subscriber.Address).toBe('{{resolve:ssm:/minecraft/budget-alert-email}}');
      }
    }
  });

  test('does not create an AWS::SSM::Parameter::Value CloudFormation parameter for the alert email', () => {
    // A dynamic reference resolves inline and is never echoed back via
    // describe-stacks; a CfnParameter of type AWS::SSM::Parameter::Value<...>
    // would be, so make sure we're not accidentally using that mechanism.
    const parameters = template.toJSON().Parameters ?? {};
    for (const param of Object.values(parameters) as Array<{ Type?: string; Default?: string }>) {
      if (typeof param.Default === 'string' && param.Default.includes('budget-alert-email')) {
        throw new Error('budget alert email must not be exposed via a CloudFormation Parameter');
      }
    }
  });
});

// ---------------------------------------------------------------------------
// Task 11 - Elastic IP
// ---------------------------------------------------------------------------

describe('Elastic IP', () => {
  let template: Template;
  beforeAll(() => { template = makeStack(); });

  test('allocates an Elastic IP in the vpc domain', () => {
    template.hasResourceProperties('AWS::EC2::EIP', {
      Domain: 'vpc',
    });
  });

  test('EIP has DeletionPolicy Retain', () => {
    const eips = template.findResources('AWS::EC2::EIP');
    for (const eip of Object.values(eips)) {
      expect(eip.DeletionPolicy).toBe('Retain');
    }
  });

  test('creates an EIP Association resource', () => {
    template.resourceCountIs('AWS::EC2::EIPAssociation', 1);
  });

  test('outputs ElasticIpAddress', () => {
    template.hasOutput('ElasticIpAddress', {});
  });

  test('outputs EipAllocationId', () => {
    template.hasOutput('EipAllocationId', {});
  });

  test('outputs MinecraftConnectionAddress', () => {
    template.hasOutput('MinecraftConnectionAddress', {});
  });
});

describe('DNS record - disabled by default', () => {
  test('no Route53 record when dnsHostname and hostedZoneId are empty', () => {
    const template = makeStack({ dnsHostname: '', hostedZoneId: '' });
    template.resourceCountIs('AWS::Route53::RecordSet', 0);
    // No DNS output either
    const outputs = template.findOutputs('DnsConnectionAddress');
    expect(Object.keys(outputs)).toHaveLength(0);
  });

  test('creates a Route53 A record when dnsHostname and hostedZoneId are set', () => {
    const template = makeStack({
      dnsHostname: 'mc.example.com',
      hostedZoneId: 'Z1234567890ABCDEF',
    });
    template.hasResourceProperties('AWS::Route53::RecordSet', {
      Type: 'A',
      Name: Match.stringLikeRegexp('mc\\.example\\.com'),
    });
  });

  test('A record uses a 60-second TTL so lookups reach the Route 53 query log', () => {
    const template = makeStack({
      dnsHostname: 'mc.example.com',
      hostedZoneId: 'Z1234567890ABCDEF',
    });
    template.hasResourceProperties('AWS::Route53::RecordSet', {
      Type: 'A',
      TTL: '60',
    });
  });

  test('outputs DnsConnectionAddress when DNS is configured', () => {
    const template = makeStack({
      dnsHostname: 'mc.example.com',
      hostedZoneId: 'Z1234567890ABCDEF',
    });
    template.hasOutput('DnsConnectionAddress', {
      Value: 'mc.example.com:25565',
    });
  });
});

// ---------------------------------------------------------------------------
// Task 13 - Wake link
// ---------------------------------------------------------------------------

describe('Wake link', () => {
  let template: Template;
  beforeAll(() => { template = makeStack(); });

  type Stmt = { Action: string | string[]; Resource: unknown; Sid?: string };
  const wakeLinkStatements = (t: Template): Stmt[] =>
    Object.entries(t.findResources('AWS::IAM::Policy'))
      .filter(([id]) => id.startsWith('WakeLinkFunction'))
      .flatMap(([, p]) => p.Properties.PolicyDocument.Statement as Stmt[]);
  const actionsOf = (s: Stmt) => (Array.isArray(s.Action) ? s.Action : [s.Action]);

  test('is enabled by default', () => {
    expect(defaultConfig.wakeLinkEnabled).toBe(true);
  });

  test('exposes a public function URL and outputs it', () => {
    template.hasResourceProperties('AWS::Lambda::Url', { AuthType: 'NONE' });
    template.hasOutput('WakeLinkUrl', {});
  });

  test('public invoke permission is only granted via the function URL', () => {
    const perms = Object.values(template.findResources('AWS::Lambda::Permission'))
      .filter(p => p.Properties.Principal === '*');
    expect(perms.length).toBeGreaterThan(0);
    for (const perm of perms) {
      const viaUrl = perm.Properties.Action === 'lambda:InvokeFunctionUrl'
        || perm.Properties.InvokedViaFunctionUrl === true;
      expect(viaUrl).toBe(true);
    }
  });

  test('passes instance, port, token parameter and idle minutes - never the token itself', () => {
    const fns = Object.entries(template.findResources('AWS::Lambda::Function'))
      .filter(([id]) => id.startsWith('WakeLinkFunction'));
    expect(fns).toHaveLength(1);
    const vars = fns[0][1].Properties.Environment.Variables;
    expect(vars.INSTANCE_ID.Ref).toMatch(/^MinecraftInstance/);
    expect(vars.SERVER_PORT).toBe(String(defaultConfig.minecraftPort));
    expect(vars.TOKEN_PARAMETER).toBe(WAKE_LINK_TOKEN_PARAMETER);
    expect(vars.IDLE_MINUTES).toBe(String(defaultConfig.idleShutdownMinutes));
    expect(Object.keys(vars).sort()).toEqual(
      ['IDLE_MINUTES', 'INSTANCE_ID', 'SERVER_ADDRESS', 'SERVER_PORT', 'TOKEN_PARAMETER'],
    );
  });

  test('shows the Elastic IP by default and the DNS name when configured', () => {
    const address = (t: Template) => Object.entries(t.findResources('AWS::Lambda::Function'))
      .find(([id]) => id.startsWith('WakeLinkFunction'))![1].Properties.Environment.Variables.SERVER_ADDRESS;
    expect(address(template)).toEqual({ Ref: 'MinecraftEip' });
    expect(address(makeStack({ dnsHostname: 'mc.example.com', hostedZoneId: 'Z1' }))).toBe('mc.example.com');
  });

  test('ec2:StartInstances is scoped to the Minecraft instance ARN only', () => {
    const starts = wakeLinkStatements(template).filter(s => actionsOf(s).includes('ec2:StartInstances'));
    expect(starts).toHaveLength(1);
    const resource = JSON.stringify(starts[0].Resource);
    expect(resource).toContain(':instance/');
    expect(resource).toMatch(/"Ref":"MinecraftInstance/);
  });

  test('ssm:GetParameter is scoped to the wake-link token parameter only', () => {
    const reads = wakeLinkStatements(template).filter(s => actionsOf(s).includes('ssm:GetParameter'));
    expect(reads).toHaveLength(1);
    expect(JSON.stringify(reads[0].Resource)).toContain(`:parameter${WAKE_LINK_TOKEN_PARAMETER}"`);
  });

  test('cannot stop, terminate, or move volumes, and has no other actions', () => {
    const actions = wakeLinkStatements(template).flatMap(actionsOf).sort();
    expect(actions).toEqual(['ec2:DescribeInstances', 'ec2:StartInstances', 'ssm:GetParameter']);
  });

  test('is not created when wakeLinkEnabled is false', () => {
    const t = makeStack({ wakeLinkEnabled: false });
    t.resourceCountIs('AWS::Lambda::Url', 0);
    expect(Object.keys(t.findOutputs('WakeLinkUrl'))).toHaveLength(0);
  });
});

// ---------------------------------------------------------------------------
// Task 12 - EC2 Instance
// ---------------------------------------------------------------------------

describe('EC2 Instance', () => {
  let template: Template;
  beforeAll(() => { template = makeStack(); });

  test('uses the configured instance type', () => {
    template.hasResourceProperties('AWS::EC2::Instance', {
      InstanceType: defaultConfig.instanceType,
    });
  });

  test('passes IDLE_SHUTDOWN_MINUTES from config to user-data', () => {
    const userData = (t: Template) => JSON.stringify(
      Object.values(t.findResources('AWS::EC2::Instance'))[0].Properties.UserData,
    );
    expect(userData(template)).toContain(
      `export IDLE_SHUTDOWN_MINUTES=\\"${defaultConfig.idleShutdownMinutes}\\"`,
    );
    expect(userData(makeStack({ idleShutdownMinutes: 0 }))).toContain(
      'export IDLE_SHUTDOWN_MINUTES=\\"0\\"',
    );
  });

  test('passes AUTO_UPGRADE_ENABLED from config to user-data, off by default', () => {
    const userData = (t: Template) => JSON.stringify(
      Object.values(t.findResources('AWS::EC2::Instance'))[0].Properties.UserData,
    );
    expect(defaultConfig.autoUpgradeEnabled).toBe(false);
    expect(userData(template)).toContain('export AUTO_UPGRADE_ENABLED=\\"false\\"');
    expect(userData(makeStack({ autoUpgradeEnabled: true }))).toContain(
      'export AUTO_UPGRADE_ENABLED=\\"true\\"',
    );
  });

  test('idle shutdown defaults to 10 minutes', () => {
    expect(defaultConfig.idleShutdownMinutes).toBe(10);
  });

  test('is tagged as the DNS wake target with the stack name', () => {
    template.hasResourceProperties('AWS::EC2::Instance', {
      Tags: Match.arrayWith([
        { Key: WAKE_TARGET_TAG_KEY, Value: 'TestStack' },
      ]),
    });
  });

  test('instanceInitiatedShutdownBehavior is stop', () => {
    template.hasResourceProperties('AWS::EC2::Instance', {
      InstanceInitiatedShutdownBehavior: 'stop',
    });
  });

  test('does not have a public IP auto-assigned (uses Elastic IP instead)', () => {
    // NetworkInterfaces AssociatePublicIpAddress should be false or absent
    const instances = template.findResources('AWS::EC2::Instance');
    for (const inst of Object.values(instances)) {
      const niList: Array<{ AssociatePublicIpAddress?: boolean }> =
        inst.Properties.NetworkInterfaces ?? [];
      for (const ni of niList) {
        if (ni.AssociatePublicIpAddress !== undefined) {
          expect(ni.AssociatePublicIpAddress).toBe(false);
        }
      }
    }
  });

  test('creates a custom resource to hand over the retained EBS volume', () => {
    template.hasResourceProperties('AWS::CloudFormation::CustomResource', {
      Device: '/dev/sdf',
      ServiceToken: Match.anyValue(),
      VolumeId: Match.anyValue(),
      InstanceId: Match.anyValue(),
    });
  });

  test('volume handoff custom resource uses device /dev/sdf', () => {
    template.hasResourceProperties('AWS::CloudFormation::CustomResource', {
      Device: '/dev/sdf',
    });
  });

  test('outputs InstanceId', () => {
    template.hasOutput('InstanceId', {});
  });

  test('outputs BackupBucketName', () => {
    template.hasOutput('BackupBucketName', {});
  });

  test('outputs EbsVolumeId', () => {
    template.hasOutput('EbsVolumeId', {});
  });
});

// ---------------------------------------------------------------------------
// Stack-level termination protection
// ---------------------------------------------------------------------------

describe('Stack termination protection', () => {
  test('is enabled on the stack', () => {
    const app = new cdk.App();
    const stack = new MinecraftStack(app, 'TestStack', {
      env: { account: '123456789012', region: 'us-west-2' },
      serverConfig: defaultConfig,
    });
    expect(stack.terminationProtection).toBe(true);
  });

  test('EC2 instance does NOT have DisableApiTermination set', () => {
    // Per plan revision #4: EC2 API termination protection is NOT set.
    // The instance is replaceable; data is protected by retained EBS + S3.
    const template = makeStack();
    const instances = template.findResources('AWS::EC2::Instance');
    for (const inst of Object.values(instances)) {
      expect(inst.Properties.DisableApiTermination).toBeUndefined();
    }
  });
});
