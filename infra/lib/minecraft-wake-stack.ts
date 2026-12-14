import * as cdk from 'aws-cdk-lib/core';
import { Duration, RemovalPolicy, ArnFormat, CfnOutput } from 'aws-cdk-lib/core';
import * as iam from 'aws-cdk-lib/aws-iam';
import * as lambda from 'aws-cdk-lib/aws-lambda';
import * as logs from 'aws-cdk-lib/aws-logs';
import * as logsDestinations from 'aws-cdk-lib/aws-logs-destinations';
import * as cr from 'aws-cdk-lib/custom-resources';
import { Construct } from 'constructs';

/**
 * DNS-triggered auto-start for the Minecraft instance.
 *
 * Flow: a player's client looks up dnsHostname (e.g. when refreshing the
 * multiplayer server list) -> Route 53 query log (CloudWatch Logs) ->
 * subscription filter -> wake Lambda -> ec2:StartInstances on the instance
 * tagged minecraft:wake-target=<MinecraftStack name>.
 *
 * Must be deployed in us-east-1: Route 53 only delivers query logs to
 * CloudWatch Logs log groups in us-east-1. The EC2 instance itself lives in
 * targetRegion; the Lambda calls EC2 there cross-region.
 *
 * Stateless - nothing here needs RemovalPolicy.RETAIN.
 */
export interface MinecraftWakeStackProps extends cdk.StackProps {
  /** Hostname players connect to, e.g. mc.example.com. */
  hostname: string;
  /** Route 53 public hosted zone that contains hostname. */
  hostedZoneId: string;
  /** Region of the Minecraft EC2 instance (MinecraftStack's region). */
  targetRegion: string;
  /** Tag key on the instance (WAKE_TARGET_TAG_KEY from minecraft-stack). */
  wakeTargetTagKey: string;
  /** Tag value on the instance - the MinecraftStack's stack name. */
  wakeTargetTagValue: string;
}

export class MinecraftWakeStack extends cdk.Stack {
  constructor(scope: Construct, id: string, props: MinecraftWakeStackProps) {
    super(scope, id, props);

    this.terminationProtection = true;

    // -------------------------------------------------------------------------
    // Route 53 query log group + the resource policy Route 53 needs to write it
    // -------------------------------------------------------------------------

    const queryLogGroupName = `/aws/route53/${props.hostedZoneId}`;
    const queryLogGroup = new logs.LogGroup(this, 'DnsQueryLogGroup', {
      logGroupName: queryLogGroupName,
      // Query logs are only a trigger - nothing reads them later.
      retention: logs.RetentionDays.ONE_DAY,
      removalPolicy: RemovalPolicy.DESTROY,
    });

    // Route 53 wants the plain log-group ARN, without the ":*" suffix that
    // LogGroup.logGroupArn (Fn::GetAtt Arn) carries.
    const queryLogGroupArn = this.formatArn({
      service: 'logs',
      resource: 'log-group',
      resourceName: queryLogGroupName,
      arnFormat: ArnFormat.COLON_RESOURCE_NAME,
    });

    const route53LogsPolicy = new logs.ResourcePolicy(this, 'Route53QueryLogsPolicy', {
      resourcePolicyName: `minecraft-route53-query-logs-${props.hostedZoneId}`,
      policyStatements: [
        new iam.PolicyStatement({
          sid: 'Route53QueryLogsToCloudWatch',
          effect: iam.Effect.ALLOW,
          principals: [new iam.ServicePrincipal('route53.amazonaws.com')],
          actions: ['logs:CreateLogStream', 'logs:PutLogEvents'],
          resources: [`${queryLogGroupArn}:*`],
          conditions: {
            // Confused-deputy guard: only this account's hosted zone.
            StringEquals: { 'aws:SourceAccount': this.account },
            ArnLike: { 'aws:SourceArn': `arn:aws:route53:::hostedzone/${props.hostedZoneId}` },
          },
        }),
      ],
    });

    // CloudFormation only models query logging as a property of an
    // AWS::Route53::HostedZone it owns. The zone here is pre-existing and
    // referenced by ID, so the config is created/deleted via the Route 53 API.
    const queryLogging = new cr.AwsCustomResource(this, 'DnsQueryLogging', {
      onCreate: {
        service: 'Route53',
        action: 'createQueryLoggingConfig',
        parameters: {
          HostedZoneId: props.hostedZoneId,
          CloudWatchLogsLogGroupArn: queryLogGroupArn,
        },
        physicalResourceId: cr.PhysicalResourceId.fromResponse('QueryLoggingConfig.Id'),
      },
      onDelete: {
        service: 'Route53',
        action: 'deleteQueryLoggingConfig',
        parameters: { Id: new cr.PhysicalResourceIdReference() },
        ignoreErrorCodesMatching: 'NoSuchQueryLoggingConfig',
      },
      policy: cr.AwsCustomResourcePolicy.fromStatements([
        new iam.PolicyStatement({
          effect: iam.Effect.ALLOW,
          actions: ['route53:CreateQueryLoggingConfig'],
          resources: [`arn:aws:route53:::hostedzone/${props.hostedZoneId}`],
        }),
        new iam.PolicyStatement({
          effect: iam.Effect.ALLOW,
          actions: ['route53:DeleteQueryLoggingConfig'],
          resources: ['arn:aws:route53:::queryloggingconfig/*'],
        }),
      ]),
      installLatestAwsSdk: false,
    });
    queryLogging.node.addDependency(queryLogGroup);
    queryLogging.node.addDependency(route53LogsPolicy);

    // -------------------------------------------------------------------------
    // Wake Lambda
    // -------------------------------------------------------------------------

    const wakeLogGroup = new logs.LogGroup(this, 'WakeFunctionLogGroup', {
      logGroupName: '/minecraft/wake',
      retention: logs.RetentionDays.ONE_MONTH,
      removalPolicy: RemovalPolicy.DESTROY,
    });

    const wakeFunction = new lambda.Function(this, 'WakeFunction', {
      runtime: lambda.Runtime.PYTHON_3_12,
      handler: 'index.handler',
      timeout: Duration.seconds(30),
      memorySize: 128,
      logGroup: wakeLogGroup,
      description: 'Starts the stopped Minecraft instance when its hostname is looked up',
      environment: {
        WAKE_HOSTNAME: props.hostname,
        TARGET_REGION: props.targetRegion,
        TAG_KEY: props.wakeTargetTagKey,
        TAG_VALUE: props.wakeTargetTagValue,
      },
      code: lambda.Code.fromInline(`
import base64
import gzip
import json
import os

import boto3
from botocore.exceptions import ClientError

HOSTNAME = os.environ["WAKE_HOSTNAME"].lower().rstrip(".")
TAG_KEY = os.environ["TAG_KEY"]
TAG_VALUE = os.environ["TAG_VALUE"]
ec2 = boto3.client("ec2", region_name=os.environ["TARGET_REGION"])


def matches(name):
    # Resolvers may randomize letter case (DNS 0x20), so compare lowercased.
    # Suffix match also catches the client's _minecraft._tcp.<host> SRV lookup.
    name = name.lower().rstrip(".")
    return name == HOSTNAME or name.endswith("." + HOSTNAME)


def queried_names(event):
    # Route 53 query log line:
    # <version> <timestamp> <zone-id> <query-name> <query-type> <rcode> ...
    payload = json.loads(gzip.decompress(base64.b64decode(event["awslogs"]["data"])))
    for log_event in payload.get("logEvents", []):
        fields = log_event.get("message", "").split()
        if len(fields) >= 5:
            yield fields[3], fields[4]


def handler(event, context):
    hits = [(name, qtype) for name, qtype in queried_names(event) if matches(name)]
    if not hits:
        return {"woke": False, "reason": "no matching query"}
    name, qtype = hits[0]

    response = ec2.describe_instances(Filters=[
        {"Name": f"tag:{TAG_KEY}", "Values": [TAG_VALUE]},
        {"Name": "instance-state-name", "Values": ["pending", "running", "stopping", "stopped"]},
    ])
    instances = [i for r in response["Reservations"] for i in r["Instances"]]

    if not instances:
        print(f"WAKE_SKIPPED query={name} {qtype}: no instance tagged {TAG_KEY}={TAG_VALUE}")
        return {"woke": False, "reason": "no instance"}
    if len(instances) > 1:
        # Only expected mid-deploy, while an old instance is being replaced.
        ids = ",".join(i["InstanceId"] for i in instances)
        print(f"WAKE_SKIPPED query={name} {qtype}: {len(instances)} tagged instances ({ids}) - deploy in progress?")
        return {"woke": False, "reason": "multiple instances"}

    instance_id = instances[0]["InstanceId"]
    state = instances[0]["State"]["Name"]
    if state != "stopped":
        print(f"WAKE_SKIPPED query={name} {qtype}: instance={instance_id} state={state}")
        return {"woke": False, "reason": f"state {state}"}

    try:
        ec2.start_instances(InstanceIds=[instance_id])
    except ClientError as exc:
        if exc.response["Error"]["Code"] == "IncorrectInstanceState":
            print(f"WAKE_SKIPPED query={name} {qtype}: instance={instance_id} changed state concurrently")
            return {"woke": False, "reason": "concurrent state change"}
        raise
    print(f"WAKE_TRIGGERED query={name} {qtype}: starting instance={instance_id}")
    return {"woke": True, "instanceId": instance_id}
`),
    });

    // Start-only, and only for the tagged instance in the target region.
    wakeFunction.addToRolePolicy(new iam.PolicyStatement({
      sid: 'DescribeInstances',
      effect: iam.Effect.ALLOW,
      actions: ['ec2:DescribeInstances'],
      resources: ['*'], // DescribeInstances does not support resource-level scoping
    }));
    wakeFunction.addToRolePolicy(new iam.PolicyStatement({
      sid: 'StartTaggedMinecraftInstance',
      effect: iam.Effect.ALLOW,
      actions: ['ec2:StartInstances'],
      resources: [`arn:aws:ec2:${props.targetRegion}:${this.account}:instance/*`],
      conditions: {
        StringEquals: {
          [`aws:ResourceTag/${props.wakeTargetTagKey}`]: props.wakeTargetTagValue,
        },
      },
    }));

    // Empty filter pattern: CloudWatch patterns are case-sensitive and DNS
    // queries may arrive in mixed case, so the hostname match is in Lambda.
    new logs.SubscriptionFilter(this, 'DnsQueryWakeSubscription', {
      logGroup: queryLogGroup,
      destination: new logsDestinations.LambdaDestination(wakeFunction),
      filterPattern: logs.FilterPattern.allEvents(),
    });

    new CfnOutput(this, 'WakeFunctionLogGroupName', {
      value: wakeLogGroup.logGroupName,
      description: 'CloudWatch log group (us-east-1) for wake Lambda decisions (WAKE_TRIGGERED / WAKE_SKIPPED)',
    });
  }
}
