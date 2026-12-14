import * as cdk from 'aws-cdk-lib/core';
import { Template, Match } from 'aws-cdk-lib/assertions';
import { MinecraftWakeStack } from '../lib/minecraft-wake-stack';
import { WAKE_TARGET_TAG_KEY } from '../lib/minecraft-stack';

const ZONE_ID = 'Z1234567890ABCDEF';

function makeWakeStack(): { stack: MinecraftWakeStack; template: Template } {
  const app = new cdk.App();
  const stack = new MinecraftWakeStack(app, 'TestWakeStack', {
    env: { account: '123456789012', region: 'us-east-1' },
    hostname: 'mc.example.com',
    hostedZoneId: ZONE_ID,
    targetRegion: 'us-west-2',
    wakeTargetTagKey: WAKE_TARGET_TAG_KEY,
    wakeTargetTagValue: 'MinecraftStack',
  });
  return { stack, template: Template.fromStack(stack) };
}

type Statement = {
  Action: string | string[];
  Resource: unknown;
  Condition?: Record<string, Record<string, string>>;
};

function wakeFunctionStatements(template: Template): Statement[] {
  const policies = template.findResources('AWS::IAM::Policy');
  const statements: Statement[] = [];
  for (const policy of Object.values(policies)) {
    const roles = JSON.stringify(policy.Properties.Roles ?? []);
    if (roles.includes('WakeFunction')) {
      statements.push(...policy.Properties.PolicyDocument.Statement);
    }
  }
  return statements;
}

const actionsOf = (stmt: Statement) => (Array.isArray(stmt.Action) ? stmt.Action : [stmt.Action]);

describe('MinecraftWakeStack', () => {
  let stack: MinecraftWakeStack;
  let template: Template;
  beforeAll(() => { ({ stack, template } = makeWakeStack()); });

  test('has termination protection enabled', () => {
    expect(stack.terminationProtection).toBe(true);
  });

  test('creates the Route 53 query log group with 1-day retention', () => {
    template.hasResourceProperties('AWS::Logs::LogGroup', {
      LogGroupName: `/aws/route53/${ZONE_ID}`,
      RetentionInDays: 1,
    });
  });

  test('logs resource policy lets only route53.amazonaws.com write, scoped to this zone', () => {
    const policies = template.findResources('AWS::Logs::ResourcePolicy');
    expect(Object.keys(policies)).toHaveLength(1);
    // PolicyDocument is an Fn::Join (it embeds the account token), so assert
    // on its serialized form.
    const doc = JSON.stringify(Object.values(policies)[0].Properties.PolicyDocument);
    expect(doc.match(/\\"Sid\\"/g)).toHaveLength(1);
    expect(doc).toContain('\\"Principal\\":{\\"Service\\":\\"route53.amazonaws.com\\"}');
    expect(doc).toContain('\\"Action\\":[\\"logs:CreateLogStream\\",\\"logs:PutLogEvents\\"]');
    expect(doc).toContain(`\\"aws:SourceArn\\":\\"arn:aws:route53:::hostedzone/${ZONE_ID}\\"`);
    expect(doc).toContain('\\"aws:SourceAccount\\"');
  });

  test('enables query logging on the configured hosted zone', () => {
    const resources = template.findResources('Custom::AWS');
    const create = JSON.stringify(Object.values(resources)[0].Properties.Create);
    expect(create).toContain('createQueryLoggingConfig');
    expect(create).toContain(ZONE_ID);
    expect(create).toContain(`log-group:/aws/route53/${ZONE_ID}`);
    // Route 53 rejects the ":*"-suffixed form of the log group ARN.
    expect(create).not.toContain(`/aws/route53/${ZONE_ID}:*`);
    const del = JSON.stringify(Object.values(resources)[0].Properties.Delete);
    expect(del).toContain('deleteQueryLoggingConfig');
  });

  test('subscribes the wake Lambda to the query log group', () => {
    template.hasResourceProperties('AWS::Logs::SubscriptionFilter', {
      LogGroupName: Match.anyValue(),
      DestinationArn: { 'Fn::GetAtt': [Match.stringLikeRegexp('^WakeFunction'), 'Arn'] },
      FilterPattern: '',
    });
  });

  test('wake Lambda gets the hostname, target region and tag via environment', () => {
    template.hasResourceProperties('AWS::Lambda::Function', {
      Environment: {
        Variables: {
          WAKE_HOSTNAME: 'mc.example.com',
          TARGET_REGION: 'us-west-2',
          TAG_KEY: WAKE_TARGET_TAG_KEY,
          TAG_VALUE: 'MinecraftStack',
        },
      },
    });
  });

  test('ec2:StartInstances is scoped to the target region and conditioned on the wake tag', () => {
    const starts = wakeFunctionStatements(template).filter(s => actionsOf(s).includes('ec2:StartInstances'));
    expect(starts).toHaveLength(1);
    expect(JSON.stringify(starts[0].Resource)).toContain('arn:aws:ec2:us-west-2:');
    expect(JSON.stringify(starts[0].Resource)).toContain(':instance/*');
    expect(starts[0].Condition).toEqual({
      StringEquals: { [`aws:ResourceTag/${WAKE_TARGET_TAG_KEY}`]: 'MinecraftStack' },
    });
  });

  test('wake Lambda cannot stop, terminate, or move volumes', () => {
    const forbidden = [
      'ec2:StopInstances',
      'ec2:TerminateInstances',
      'ec2:AttachVolume',
      'ec2:DetachVolume',
      'ec2:*',
    ];
    const actions = wakeFunctionStatements(template).flatMap(actionsOf);
    expect(actions.length).toBeGreaterThan(0);
    for (const action of forbidden) {
      expect(actions).not.toContain(action);
    }
  });
});
