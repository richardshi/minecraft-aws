#!/usr/bin/env node
import * as cdk from 'aws-cdk-lib/core';
import { MinecraftStack, WAKE_TARGET_TAG_KEY } from '../lib/minecraft-stack.js';
import { MinecraftWakeStack } from '../lib/minecraft-wake-stack.js';
import { defaultConfig, resolveConfigFromEnv } from '../config/server-config.js';

const app = new cdk.App();
const deployConfig = resolveConfigFromEnv(defaultConfig);

const minecraftStack = new MinecraftStack(app, 'MinecraftStack', {
  env: {
    account: process.env.CDK_DEFAULT_ACCOUNT,
    region: deployConfig.region,
  },
  serverConfig: deployConfig,
});

// DNS-triggered auto-start. Route 53 only delivers query logs to us-east-1,
// so this is a separate stack there. It finds the instance by tag, so it has
// no cross-stack references to MinecraftStack.
if (deployConfig.autoStartOnDnsLookup && deployConfig.dnsHostname && deployConfig.hostedZoneId) {
  new MinecraftWakeStack(app, 'MinecraftWakeStack', {
    env: {
      account: process.env.CDK_DEFAULT_ACCOUNT,
      region: 'us-east-1',
    },
    hostname: deployConfig.dnsHostname,
    hostedZoneId: deployConfig.hostedZoneId,
    targetRegion: deployConfig.region,
    wakeTargetTagKey: WAKE_TARGET_TAG_KEY,
    wakeTargetTagValue: minecraftStack.stackName,
  });
}
