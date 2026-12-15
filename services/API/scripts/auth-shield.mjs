import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { App, CfnOutput, CfnResource, Duration, Stack, Token } from 'aws-cdk-lib';
import { LambdaAction } from 'aws-cdk-lib/aws-cloudwatch-actions';
import { PolicyStatement } from 'aws-cdk-lib/aws-iam';
import { Code, Function as Lambda, Runtime } from 'aws-cdk-lib/aws-lambda';
import { LogGroup, RetentionDays } from 'aws-cdk-lib/aws-logs';
import { addAuthProtection } from '../amplify/infrastructure/auth-protection.ts';

const account = '820323452649';
const region = 'us-east-1';
const read = file => readFileSync(new URL(file, import.meta.url), 'utf8');

export function authShield(app, outputs = JSON.parse(read('../amplify_outputs.json'))) {
  const { auth, custom } = outputs;
  const { user_pool_id: userPoolId, user_pool_client_id: clientId } = auth;
  const { alarmTopicArn, logsKeyArn } = custom;
  const gateway = custom.protectedClientId;
  const enforced = custom.enforceProtectedSignIn === true;
  if ((gateway !== undefined && (typeof gateway !== 'string' || !/^[\w+]{1,128}$/.test(gateway) || gateway === clientId)) ||
      (custom.enforceProtectedSignIn !== undefined && typeof custom.enforceProtectedSignIn !== 'boolean') ||
      (Boolean(gateway) !== (custom.protectedSignIn === true)) || (enforced && !gateway)) {
    throw new Error('Inconsistent HeyTim protected sign-in configuration.');
  }
  if (custom.environment !== 'production' || auth.aws_region !== region ||
      userPoolId !== 'us-east-1_biJejrNQF' || clientId !== '5jvibhljen2qphi7t2kkqribdm' ||
      !alarmTopicArn.startsWith(`arn:aws:sns:${region}:${account}:amplify-d17sj7dvhx07c-main-`) ||
      !alarmTopicArn.includes('-ServiceAlarms') ||
      !logsKeyArn.startsWith(`arn:aws:kms:${region}:${account}:key/`) ||
      /[*?]/.test(alarmTopicArn + logsKeyArn)) {
    throw new Error('Unexpected HeyTim production authentication target.');
  }
  const userPoolArn = `arn:aws:cognito-idp:${region}:${account}:userpool/${userPoolId}`;
  const stack = new Stack(app, 'HeyTimAuthShield', { env: { account, region } });
  const fn = (id, module, timeout, environment = {}) => new Lambda(stack, id, {
    runtime: Runtime.PYTHON_3_13, handler: 'index.handler', environment,
    code: Code.fromInline(read(`../amplify/auth/shield/${module}.py`)),
    timeout: Duration.seconds(timeout),
    logGroup: new LogGroup(stack, id + 'Logs', { retention: RetentionDays.TWO_WEEKS }),
  });

  // Forward through an IAM principal with narrowly scoped SNS and KMS access.
  // The existing Amplify topic and its key stay entirely owned by that stack.
  const notify = fn('Notify', 'notify', 20, { ALARM_TOPIC_ARN: alarmTopicArn });
  notify.addToRolePolicy(new PolicyStatement({ actions: ['sns:Publish'], resources: [alarmTopicArn] }));
  notify.addToRolePolicy(new PolicyStatement({
    actions: ['kms:GenerateDataKey*', 'kms:Decrypt'], resources: [logsKeyArn],
    conditions: { StringEquals: { 'kms:ViaService': `sns.${region}.amazonaws.com` } },
  }));
  const { acl, association, failureAlarm, blockedAlarm } = addAuthProtection({
    stack, userPoolArn, userPoolId, clientIds: gateway ? [clientId, gateway] : [clientId],
    disableDirectAuth: enforced,
    alarmAction: new LambdaAction(notify, { useUniquePermissionId: true }),
  });

  const check = fn('Check', 'check', 120);
  check.addToRolePolicy(new PolicyStatement({
    actions: ['cognito-idp:DescribeUserPoolClient', 'cognito-idp:GetWebACLForResource'],
    resources: [userPoolArn],
  }));
  check.addToRolePolicy(new PolicyStatement({
    actions: ['wafv2:GetWebACLForResource', 'wafv2:GetWebACL'],
    resources: [`arn:aws:wafv2:${region}:${account}:regional/webacl/*/*`],
  }));
  check.addToRolePolicy(new PolicyStatement({
    actions: ['sns:GetTopicAttributes'], resources: [alarmTopicArn],
  }));
  const validate = phase => new CfnResource(stack, phase + 'Association', {
    type: 'AWS::CloudFormation::CustomResource',
    properties: {
      ServiceToken: check.functionArn, ServiceTimeout: 180,
      Phase: phase, Revision: process.env.GITHUB_SHA ?? 'local',
      PoolArn: userPoolArn, ClientId: clientId, WebAclArn: acl.attrArn,
      ProtectedClientId: gateway ?? '', Enforced: String(enforced),
      TopicArn: alarmTopicArn, KeyArn: logsKeyArn,
    },
  });
  association.node.addDependency(validate('Before'));
  const verified = validate('After');
  verified.node.addDependency(association);
  new CfnOutput(stack, 'VerifiedAssociation', { value: Token.asString(verified.getAtt('Status')) });
  new CfnOutput(stack, 'WebAclArn', { value: acl.attrArn });
  new CfnOutput(stack, 'FailureAlarmName', { value: failureAlarm.alarmName });
  new CfnOutput(stack, 'BlockedAlarmName', { value: blockedAlarm.alarmName });
  return stack;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const app = new App();
  authShield(app);
  app.synth();
}
