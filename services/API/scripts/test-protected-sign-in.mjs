import assert from 'node:assert/strict';
import test from 'node:test';
import { App, Stack } from 'aws-cdk-lib';
import { Template } from 'aws-cdk-lib/assertions';
import { DynamoDBDocumentClient } from '@aws-sdk/lib-dynamodb';
import {
  addProtectedSignIn, createAuthState, signInPolicy,
} from '../amplify/infrastructure/protected-sign-in.ts';

test('the new client has a server-only secret and a dedicated ephemeral state table', () => {
  const app = new App();
  const stack = new Stack(app, 'ProtectedSignInTest');
  const table = createAuthState(stack);
  addProtectedSignIn(stack, 'us-east-1_TestPool', table);
  const template = Template.fromStack(stack);
  template.resourceCountIs('AWS::Cognito::UserPool', 0);
  template.hasResourceProperties('AWS::Cognito::UserPoolClient', {
    UserPoolId: 'us-east-1_TestPool', GenerateSecret: true, EnableTokenRevocation: true,
    AuthSessionValidity: 3, PreventUserExistenceErrors: 'ENABLED',
    AllowedOAuthFlowsUserPoolClient: false,
  });
  template.hasResourceProperties('AWS::DynamoDB::Table', {
    TimeToLiveSpecification: { AttributeName: 'expiresAt', Enabled: true },
  });
  const [entry] = Object.values(template.findResources('AWS::Lambda::Function'));
  assert.equal(entry.Properties.Environment.Variables.PASSKEYS_ENABLED, String(signInPolicy.passkeysEnabled));
  assert.deepEqual(Object.keys(entry.Properties.Environment.Variables).filter(k => k.startsWith('AUTH_')).sort(),
    ['AUTH_CLIENT_ID', 'AUTH_TABLE_NAME', 'AUTH_USER_POOL_ID']);
  const statements = Object.values(template.findResources('AWS::IAM::Policy'))
    .flatMap(entry => entry.Properties.PolicyDocument.Statement);
  assert.deepEqual(statements.flatMap(s => s.Action).sort(), [
    'cognito-idp:DescribeUserPoolClient', 'dynamodb:DeleteItem', 'dynamodb:GetItem',
    'dynamodb:PutItem', 'dynamodb:UpdateItem',
  ]);
  assert.ok(statements.every(s => s.Resource !== '*'));
  assert.equal(signInPolicy.mode, 'transition');
  assert.equal(signInPolicy.passkeysEnabled, false);
});

test('Cognito delivery guard shares a budget across clients and keeps templates intact', async t => {
  Object.assign(process.env, { AUTH_TABLE_NAME: 'Messages', AWS_REGION: 'us-east-1',
    AWS_ACCESS_KEY_ID: 'mock', AWS_SECRET_ACCESS_KEY: 'mock', AWS_ENDPOINT_URL: 'http://127.0.0.1:1' });
  const { handler } = await import('../amplify/auth/delivery/handler.ts');
  const writes = [];
  t.mock.method(DynamoDBDocumentClient.prototype, 'send', async command => {
    writes.push(command.input);
    if (writes.length >= 3) throw new Error('private error');
  });
  const event = (triggerSource, clientId) => ({
    triggerSource, callerContext: { clientId }, request: { userAttributes: { email: 'Member@Example.com' } },
    response: { emailMessage: 'untouched' },
  });
  const first = event('CustomMessage_Authentication', 'public');
  assert.deepEqual(await handler(first), first);
  await handler(event('CustomMessage_ResendCode', 'protected'));
  assert.deepEqual(writes[0].Key, writes[1].Key);
  assert.doesNotMatch(JSON.stringify(writes), /member|example/i);
  await assert.rejects(handler(event('CustomMessage_SignUp', 'public')), /Unable to send a code/);
  await handler(event('CustomMessage_AdminCreateUser', 'public'));
  assert.equal(writes.length, 3);
});
