import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { App } from 'aws-cdk-lib';
import { Template } from 'aws-cdk-lib/assertions';

import { authShield } from './auth-shield.mjs';

const outputs = JSON.parse(readFileSync(new URL('../amplify_outputs.json', import.meta.url)));
const { Resources, Outputs } = Template.fromStack(authShield(new App())).toJSON();
const entries = type => Object.entries(Resources).filter(([, item]) => item.Type === type);

test('deployment rejects alternate accounts, pools, clients and unexpected notification resources', () => {
  for (const [section, key] of [
    ['auth', 'aws_region'], ['auth', 'user_pool_id'], ['auth', 'user_pool_client_id'],
    ['custom', 'environment'], ['custom', 'alarmTopicArn'], ['custom', 'logsKeyArn'],
  ]) {
    const changed = structuredClone(outputs);
    changed[section][key] = 'other';
    assert.throws(() => authShield(new App(), changed), /Unexpected HeyTim production/);
  }
});

test('transition preserves public sign-up and enforcement requires a second client', () => {
  const next = structuredClone(outputs);
  next.custom.enforceProtectedSignIn = true;
  delete next.custom.protectedClientId;
  assert.throws(() => authShield(new App(), next), /Inconsistent/);
  next.custom.protectedSignIn = true;
  next.custom.protectedClientId = next.auth.user_pool_client_id;
  assert.throws(() => authShield(new App(), next), /Inconsistent/);
  next.custom.protectedClientId = 'gateway';
  for (const enabled of [false, true]) {
    next.custom.enforceProtectedSignIn = enabled;
    const { Resources } = Template.fromStack(authShield(new App(), next)).toJSON();
    const { Rules } = Resources.AuthWebAcl.Properties;
    assert.equal(Rules.some(r => r.Name === 'BlockDirectSignUp'), enabled);
    assert.equal(Resources.BeforeAssociation.Properties.ProtectedClientId, 'gateway');
    assert.equal(Resources.AfterAssociation.Properties.Enforced, String(enabled));
    const alarm = Object.values(Resources).find(r => r.Type === 'AWS::CloudWatch::Alarm' && r.Properties.Metrics);
    assert.match(JSON.stringify(alarm.Properties.Metrics), /gateway/);
  }
});

test('the standalone stack only associates the ACL after preflight and verifies it before completion', () => {
  assert.equal(entries('AWS::Cognito::UserPool').length, 0);
  assert.equal(entries('AWS::Cognito::UserPoolClient').length, 0);
  assert.equal(entries('AWS::KMS::Key').length, 0);
  assert.equal(entries('AWS::SNS::Topic').length, 0);
  const [[id, association]] = entries('AWS::WAFv2::WebACLAssociation');
  assert.deepEqual(association.DependsOn, ['BeforeAssociation']);
  assert.deepEqual(Resources.AfterAssociation.DependsOn, [id]);
  for (const phase of ['Before', 'After']) {
    const props = Resources[phase+'Association'].Properties;
    assert.equal(props.Phase, phase);
    assert.equal(props.PoolArn, association.Properties.ResourceArn);
    assert.deepEqual(props.WebAclArn, association.Properties.WebACLArn);
    assert.equal(props.ClientId, outputs.auth.user_pool_client_id);
  }
  assert.deepEqual(Outputs.VerifiedAssociation.Value, { 'Fn::GetAtt': ['AfterAssociation', 'Status'] });
});

test('both alarm actions and the notification principal have narrow resource grants', () => {
  const permissions = entries('AWS::Lambda::Permission').map(([, r]) => r.Properties);
  assert.equal(permissions.length, 2);
  for (const [id] of entries('AWS::CloudWatch::Alarm')) {
    assert.ok(permissions.some(r => r.Principal === 'lambda.alarms.cloudwatch.amazonaws.com' &&
      r.SourceArn['Fn::GetAtt'][0] === id && r.SourceAccount === '820323452649'));
  }
  const statements = entries('AWS::IAM::Policy').flatMap(([, r]) => r.Properties.PolicyDocument.Statement);
  assert.equal(statements.find(s => s.Action === 'sns:Publish').Resource, outputs.custom.alarmTopicArn);
  assert.equal(statements.find(s => s.Action.includes('kms:Decrypt')).Resource, outputs.custom.logsKeyArn);
  assert.ok(statements.every(s => s.Resource !== '*'));
});

test('deployed inline handlers fail closed on conflicts, validate the topic and redact events', () => {
  const lambdas = Object.fromEntries(entries('AWS::Lambda::Function').map(([id, entry]) =>
    [id.startsWith('Notify') ? 'notify' : 'check', entry.Properties.Code.ZipFile]));
  execFileSync('python3', ['-c', `
import json, os, sys
from unittest.mock import MagicMock
code = json.load(sys.stdin)
sdk = sys.modules['boto3'] = MagicMock()
sys.modules['cfnresponse'] = MagicMock()
api = sdk.client.return_value
run = {}
exec(code['check'], run)
props = dict(Phase='Before', PoolArn='arn/userpool', ClientId='public', TopicArn='topic', KeyArn='arn/key', WebAclArn='mine')
api.describe_user_pool_client.return_value = {'UserPoolClient': {'ExplicitAuthFlows': ['ALLOW_USER_AUTH', 'ALLOW_REFRESH_TOKEN_AUTH']}}
topic = {'SubscriptionsConfirmed': '1', 'KmsMasterKeyId': 'key'}
api.get_topic_attributes.return_value = {'Attributes': topic}
api.get_web_acl_for_resource.return_value = {}
run['check'](props)
api.get_web_acl_for_resource.return_value = {'WebACL': {'ARN': 'other'}}
for reason in ('different firewall', 'confirmed subscription'):
    try:
        run['check'](props)
        raise AssertionError('expected preflight to stop')
    except ValueError as exc:
        assert reason in str(exc)
    topic['SubscriptionsConfirmed'] = '0'
topic['SubscriptionsConfirmed'] = '1'
api.get_web_acl_for_resource.return_value = {'WebACL': {'ARN': 'mine'}}
run['check']({**props, 'Phase':'After'})
def describe(UserPoolId, ClientId):
    client = {'ExplicitAuthFlows': ['ALLOW_REFRESH_TOKEN_AUTH']}
    if ClientId == 'gateway':
        client['ClientSecret'] = True
        client['ExplicitAuthFlows'].append('ALLOW_USER_AUTH')
    return {'UserPoolClient': client}
api.describe_user_pool_client.side_effect = describe
run['check']({**props, 'ProtectedClientId':'gateway', 'Enforced':'true'})
for extra in [dict(), dict(Enforced='true'), dict(ProtectedClientId='wrong', Enforced='true')]:
    try:
        run['check']({**props, **extra})
        raise AssertionError('unsafe cutover')
    except ValueError:
        pass
os.environ['ALARM_TOPIC_ARN'] = 'topic'
exec(code['notify'], run)
for name in ('SignInFailureAlarm', 'SignInBlockedAlarm'):
    run['handler']({'alarmData':{'alarmName':name,'state':{'value':'ALARM', 'reason':'sensitive'}}}, None)
    sent = api.publish.call_args.kwargs
    assert sent['TopicArn'] == 'topic' and name in sent['Message'] and 'sensitive' not in str(sent)
assert api.publish.call_count == 2
`], { input: JSON.stringify(lambdas) });
});
