import assert from 'node:assert/strict';
import test from 'node:test';

import { App, Stack } from 'aws-cdk-lib';
import { Template } from 'aws-cdk-lib/assertions';
import { LambdaAction } from 'aws-cdk-lib/aws-cloudwatch-actions';
import { Code, Function, Runtime } from 'aws-cdk-lib/aws-lambda';

import { addAuthProtection } from '../amplify/infrastructure/auth-protection.ts';

const env = { account: '123456789012', region: 'us-east-1' };
const userPoolId = 'us-east-1_TestPool';
const userPoolArn = `arn:aws:cognito-idp:${env.region}:${env.account}:userpool/${userPoolId}`;
const clientIds = ['publicclient', 'confidentialclient'];

function synth(options = {}) {
  const app = new App({ context: { '@aws-cdk/core:validateAgainstDefaultRules': true } });
  const stack = new Stack(app, 'Test', { env });
  const notifier = new Function(stack, 'Notify', {
    code: Code.fromInline('exports.handler = async () => {};'),
    handler: 'index.handler', runtime: Runtime.NODEJS_22_X,
  });
  const alarmAction = new LambdaAction(notifier, { useUniquePermissionId: true });
  const result = addAuthProtection({ stack, userPoolId, userPoolArn, clientIds, alarmAction, ...options });
  assert.ok(result.acl && result.association && result.failureAlarm && result.blockedAlarm);
  return Template.fromStack(stack);
}

const template = synth();
const [[aclId, { Properties: acl }]] = Object.entries(template.findResources('AWS::WAFv2::WebACL'));
const target = name => `AWSCognitoIdentityProviderService.${name}`;

test('the regional ACL protects only the specified pool and does not sample credentials', () => {
  template.resourceCountIs('AWS::WAFv2::WebACL', 1);
  template.resourceCountIs('AWS::WAFv2::WebACLAssociation', 1);
  template.hasResourceProperties('AWS::WAFv2::WebACLAssociation', {
    ResourceArn: userPoolArn, WebACLArn: { 'Fn::GetAtt': [aclId, 'Arn'] },
  });
  template.resourceCountIs('AWS::WAFv2::LoggingConfiguration', 0);
  assert.equal(acl.Scope, 'REGIONAL');
  assert.deepEqual(acl.DefaultAction, { Allow: {} });
  for (const item of [acl, ...acl.Rules]) {
    assert.equal(item.VisibilityConfig.CloudWatchMetricsEnabled, true);
    assert.equal(item.VisibilityConfig.SampledRequestsEnabled, false);
  }
});

function matchFields(statements) {
  return Object.fromEntries(statements.map(({ ByteMatchStatement: match }) => {
    assert.equal(match.PositionalConstraint, 'EXACTLY');
    const body = match.FieldToMatch.JsonBody;
    if (!body) return [match.FieldToMatch.SingleHeader.Name, match.SearchString];
    assert.equal(body.MatchScope, 'VALUE');
    assert.equal(body.OversizeHandling, 'MATCH');
    assert.equal(body.InvalidFallbackBehavior, 'MATCH');
    assert.equal(body.MatchPattern.IncludedPaths.length, 1);
    return [body.MatchPattern.IncludedPaths[0], match.SearchString];
  }));
}

test('rate limits apply separately to initial sign-ins and challenge submissions, excluding refresh and proxy', () => {
  assert.equal(acl.Rules.length, 3);
  const [starts, checks] = acl.Rules.slice(0, 2).map(({ Action, Statement }) => {
    assert.deepEqual(Action, { Block: {} });
    const rate = Statement.RateBasedStatement;
    assert.equal(rate.AggregateKeyType, 'IP');
    assert.equal(rate.EvaluationWindowSec, 60);
    return { limit: rate.Limit, fields: matchFields(rate.ScopeDownStatement.AndStatement.Statements) };
  });
  assert.deepEqual(starts, {
    limit: 10,
    fields: { '/ClientId': clientIds[0], 'x-amz-target': target('InitiateAuth'), '/AuthFlow': 'USER_AUTH' },
  });
  assert.deepEqual(checks, {
    limit: 20,
    fields: { '/ClientId': clientIds[0], 'x-amz-target': target('RespondToAuthChallenge') },
  });
});

test('a shared burst limit applies to direct challenge responses after IP throttling', () => {
  const burst = acl.Rules[2];
  assert.deepEqual(burst.Action, { Block: {} });
  assert.ok(burst.Priority > acl.Rules[1].Priority);
  assert.deepEqual(burst.Statement.RateBasedStatement, {
    AggregateKeyType: 'CONSTANT', EvaluationWindowSec: 60, Limit: 90,
    ScopeDownStatement: acl.Rules[1].Statement.RateBasedStatement.ScopeDownStatement,
  });
});

test('the standalone stack works before proxy deployment without matching a client ID', () => {
  const standalone = synth({ clientIds: [clientIds[0]] });
  const rules = standalone.findResources('AWS::WAFv2::WebACL')[aclId].Properties.Rules;
  const [starts, checks, burst] = rules.map(rule => rule.Statement.RateBasedStatement.ScopeDownStatement);
  assert.deepEqual(matchFields(starts.AndStatement.Statements), {
    'x-amz-target': target('InitiateAuth'), '/AuthFlow': 'USER_AUTH',
  });
  assert.deepEqual(matchFields([checks]), { 'x-amz-target': target('RespondToAuthChallenge') });
  assert.deepEqual(burst, checks);
  assert.ok(!JSON.stringify(rules).includes('/ClientId'));
  standalone.resourceCountIs('AWS::KMS::Key', 0);
  standalone.resourceCountIs('AWS::SNS::TopicPolicy', 0);
  standalone.resourceCountIs('AWS::Cognito::UserPool', 0);
});

test('only after migration, block registration and confirmation on the public client', () => {
  const migrated = synth({ disableDirectAuth: true });
  const rules = migrated.findResources('AWS::WAFv2::WebACL')[aclId].Properties.Rules;
  assert.deepEqual(rules.slice(0, 3), acl.Rules);
  assert.equal(rules.length, 4);
  assert.equal(rules[3].VisibilityConfig.SampledRequestsEnabled, false);
  assert.deepEqual(rules[3].Action, { Block: {} });
  const [client, operations] = rules[3].Statement.AndStatement.Statements;
  assert.deepEqual(matchFields([client]), { '/ClientId': clientIds[0] });
  assert.deepEqual(operations.OrStatement.Statements.map(op => matchFields([op])['x-amz-target']),
    ['SignUp', 'ConfirmSignUp', 'ResendConfirmationCode'].map(target));
});

test('a minute of failed requests across clients, or any WAF block, triggers the notification action', () => {
  const alarms = Object.values(template.findResources('AWS::CloudWatch::Alarm')).map(r => r.Properties);
  const [notifier] = Object.keys(template.findResources('AWS::Lambda::Function'));
  template.resourceCountIs('AWS::Lambda::Permission', 2);
  assert.equal(alarms.length, 2);
  for (const alarm of alarms) {
    assert.equal(alarm.EvaluationPeriods, 1);
    assert.equal(alarm.ComparisonOperator, 'GreaterThanOrEqualToThreshold');
    assert.equal(alarm.TreatMissingData, 'notBreaching');
    assert.deepEqual(alarm.AlarmActions, [{ 'Fn::GetAtt': [notifier, 'Arn'] }]);
  }
  const waf = alarms.find(a => a.Namespace === 'AWS/WAFV2');
  assert.equal(waf.MetricName, 'BlockedRequests');
  assert.equal(waf.Period, 60);
  assert.equal(waf.Threshold, 1);
  assert.equal(waf.Statistic, 'Sum');
  assert.deepEqual(waf.Dimensions, [
    { Name: 'Region', Value: env.region }, { Name: 'Rule', Value: 'ALL' },
    { Name: 'WebACL', Value: acl.VisibilityConfig.MetricName },
  ]);
  const cognito = alarms.find(a => a.Metrics);
  assert.equal(cognito.Threshold, 10);
  assert.equal(cognito.Metrics.find(m => m.ReturnData).Expression, '(requests0 - successes0) + (requests1 - successes1)');
  clientIds.forEach((id, i) => {
    for (const [name, statistic] of [['requests', 'SampleCount'], ['successes', 'Sum']]) {
      const stat = cognito.Metrics.find(m => m.Id === `${name}${i}`).MetricStat;
      assert.equal(stat.Stat, statistic);
      assert.equal(stat.Period, 60);
      assert.deepEqual(stat.Metric, {
        Namespace: 'AWS/Cognito', MetricName: 'SignInSuccesses',
        Dimensions: [{ Name: 'UserPool', Value: userPoolId }, { Name: 'UserPoolClient', Value: id }],
      });
    }
  });
});

test('a missing public client ID fails synthesis', () => {
  assert.throws(() => synth({ clientIds: [] }), /public client ID/);
});
