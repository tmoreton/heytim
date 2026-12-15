import assert from 'node:assert/strict';
import { createHash, createHmac } from 'node:crypto';
import { test } from 'node:test';

import {
  CodeMismatchException, CognitoIdentityProviderClient, NotAuthorizedException,
  UserNotConfirmedException, UsernameExistsException,
} from '@aws-sdk/client-cognito-identity-provider';
import { ConditionalCheckFailedException, TransactionCanceledException } from '@aws-sdk/client-dynamodb';
import { DynamoDBDocumentClient } from '@aws-sdk/lib-dynamodb';

// The AWS clients are stubbed below. Never let a broken mock reach a real account.
Object.assign(process.env, {
  AWS_REGION: 'us-east-1', AWS_ENDPOINT_URL: 'http://127.0.0.1:1',
  AWS_ACCESS_KEY_ID: 'mock', AWS_SECRET_ACCESS_KEY: 'mock',
  AUTH_CLIENT_ID: 'private-client', AUTH_USER_POOL_ID: 'test-pool', AUTH_TABLE_NAME: 'AuthTable',
  PASSKEYS_ENABLED: 'false',
});
const { handler } = await import('../amplify/auth/protection/handler.ts');

const email = 'reader@example.org';
const secret = 'fixture-client-secret';
const hash = createHmac('sha256', secret).update(email + 'private-client').digest('base64');
const challenge = { ChallengeName: 'EMAIL_OTP', Session: 'upstream-session' };
const tokens = { AccessToken: 'access', IdToken: 'id', RefreshToken: 'refresh', ExpiresIn: 3600 };
const begin = {
  AuthFlow: 'USER_AUTH', ClientId: 'untrusted',
  AuthParameters: { USERNAME: ' Reader@Example.ORG ', PREFERRED_CHALLENGE: 'EMAIL_OTP' },
};
const signUp = { Username: email, ClientMetadata: { inviteKind: 'bot', inviteToken: 'invitation' } };
const answer = Session => ({
  ChallengeName: 'EMAIL_OTP', Session,
  ChallengeResponses: { USERNAME: email, EMAIL_OTP_CODE: '12345678' },
});
const confirm = Session => ({ Username: email, Session, ConfirmationCode: '123456' });

async function post(operation, body, overrides = {}) {
  const response = await handler({
    requestContext: { http: { method: 'POST', sourceIp: '192.0.2.14' } },
    headers: { 'x-forwarded-for': '203.0.113.1' }, pathParameters: { operation },
    body: JSON.stringify(body), ...overrides,
  });
  assert.equal(response.headers['cache-control'], 'no-store');
  assert.doesNotMatch(response.body, /fixture-client-secret|upstream-session|private-error|private-client|reader@example/i);
  return { status: response.statusCode, ...JSON.parse(response.body) };
}

function fixture(t, actions = []) {
  const requests = [];
  const writes = [];
  const records = new Map();
  const state = { requests, writes, records };
  t.mock.method(CognitoIdentityProviderClient.prototype, 'send', async command => {
    if (command.constructor.name === 'DescribeUserPoolClientCommand') {
      return { UserPoolClient: { ClientSecret: secret } };
    }
    requests.push({ operation: command.constructor.name, ...command.input });
    const action = actions.shift();
    if (action instanceof Error) throw action;
    if (!action) throw new Error('Unexpected Cognito request');
    return action;
  });
  t.mock.method(DynamoDBDocumentClient.prototype, 'send', async command => {
    const { Key, Item, TransactItems } = command.input;
    switch (command.constructor.name) {
      case 'GetCommand': return { Item: records.get(Key.id) };
      case 'PutCommand': records.set(Item.id, Item); break;
      case 'DeleteCommand': records.delete(Key.id); break;
      case 'UpdateCommand':
        writes.push(Key.id);
        if (Key.id.startsWith(state.blocked + '#')) throw new ConditionalCheckFailedException({});
        break;
      case 'TransactWriteCommand':
        writes.push(...TransactItems.map(i => i.Update.Key.id));
        if (state.blocked === 'check') throw new TransactionCanceledException({
          CancellationReasons: [{ Code: 'ConditionalCheckFailed' }, { Code: 'None' }],
        });
        break;
      default: throw new Error('Unexpected database request');
    }
    return {};
  });
  return state;
}

test('only approved operations, post bodies, trusted IPs and first factors are accepted', async t => {
  const f = fixture(t);
  const invalid = [
    ['AdminInitiateAuth', begin], ['InitiateAuth', begin, { body: '{' }],
    ['InitiateAuth', begin, { requestContext: { http: { method: 'POST' } } }],
    ['InitiateAuth', begin, { requestContext: { http: { sourceIp: '192.0.2.1', method: 'GET' } } }],
    ['InitiateAuth', { ...begin, AuthFlow: 'REFRESH_TOKEN_AUTH' }],
    ['InitiateAuth', { ...begin, AuthParameters: { USERNAME: email, PREFERRED_CHALLENGE: 'PASSWORD' } }],
    ['RespondToAuthChallenge', { ...answer('forged'), ChallengeName: 'SELECT_CHALLENGE' }],
    ['SignUp', { Username: email }], ['RevokeToken', { Token: 1234 }],
  ];
  for (const request of invalid) assert.equal((await post(...request)).status, 400);
  assert.equal(f.requests.length, 0);
});

test('a code is bound to one account, method and opaque handle and consumed once', async t => {
  const f = fixture(t, [challenge, { AuthenticationResult: tokens, Session: 'upstream-session' }]);
  const first = await post('InitiateAuth', {
    ...begin, Session: 'ignored-session', ClientMetadata: { skipCheck: true },
  });
  assert.equal(first.status, 200);
  assert.match(first.Session, /^[a-zA-Z0-9_-]{43}$/);
  assert.deepEqual(f.requests[0], {
    operation: 'InitiateAuthCommand', ClientId: 'private-client', AuthFlow: 'USER_AUTH',
    AuthParameters: { USERNAME: email, PREFERRED_CHALLENGE: 'EMAIL_OTP', SECRET_HASH: hash },
  });
  assert.equal(f.writes[0], 'ip#' + createHash('sha256').update('192.0.2.14').digest('hex'));
  const stored = JSON.stringify([...f.records.values()]);
  assert.ok(!stored.includes(email) && !stored.includes(first.Session));
  const wrong = answer(first.Session);
  wrong.ChallengeResponses.USERNAME = 'unrelated@example.org';
  assert.equal((await post('RespondToAuthChallenge', wrong)).status, 400);
  assert.equal((await post('ConfirmSignUp', confirm(first.Session))).status, 400);
  assert.equal((await post('RespondToAuthChallenge', answer('upstream-session'))).status, 400);
  assert.equal(f.requests.length, 1);

  const good = answer(first.Session);
  good.ChallengeResponses.ANSWER = 'ignored';
  good.ChallengeResponses.SECRET_HASH = 'ignored';
  const result = await post('RespondToAuthChallenge', good);
  assert.deepEqual(result, { status: 200, AuthenticationResult: tokens });
  assert.deepEqual(f.requests[1], {
    operation: 'RespondToAuthChallengeCommand', ClientId: 'private-client', Session: challenge.Session,
    ChallengeName: 'EMAIL_OTP',
    ChallengeResponses: { USERNAME: email, SECRET_HASH: hash, EMAIL_OTP_CODE: '12345678' },
  });
  assert.equal(f.records.size, 0);
  assert.equal((await post('RespondToAuthChallenge', good)).status, 400);
  assert.equal(f.requests.length, 2);
});

test('expired handles and blocked sends or guesses never reach Cognito', async t => {
  const f = fixture(t, [challenge]);
  for (const scope of ['ip', 'send']) {
    f.blocked = scope;
    assert.equal((await post('InitiateAuth', begin)).status, 429);
  }
  f.blocked = 'check';
  const { Session } = await post('InitiateAuth', begin);
  assert.equal((await post('RespondToAuthChallenge', answer(Session))).status, 429);
  f.blocked = null;
  f.records.values().next().value.expiresAt = 1;
  assert.equal((await post('RespondToAuthChallenge', answer(Session))).__type, 'ExpiredCodeException');
  assert.equal(f.requests.length, 1);
});

test('new invitees confirm against server sessions and receive only tokens from automatic sign-in', async t => {
  const f = fixture(t, [
    { Session: 'original' }, { Session: 'confirmed' }, { AuthenticationResult: tokens },
  ]);
  const first = await post('SignUp', {
    ...signUp, UserAttributes: [{ Name: 'email', Value: 'ignored' }],
    ClientMetadata: { ...signUp.ClientMetadata, ignored: 'malformed' },
  });
  assert.equal(first.ChallengeName, 'SIGN_UP');
  assert.deepEqual(f.requests[0].UserAttributes, [{ Name: 'email', Value: email }]);
  assert.deepEqual(f.requests[0].ClientMetadata, signUp.ClientMetadata);
  assert.equal(f.requests[0].SecretHash, hash);
  const result = await post('ConfirmSignUp', confirm(first.Session));
  assert.deepEqual(result, { status: 200, AuthenticationResult: tokens });
  assert.equal(f.requests[1].Session, 'original');
  assert.equal(f.requests[1].SecretHash, hash);
  assert.equal(f.requests[2].Session, 'confirmed');
  assert.deepEqual(f.requests[2].AuthParameters, { USERNAME: email, SECRET_HASH: hash });
});

test('existing invitees and unconfirmed users each spend one send reservation', async t => {
  const f = fixture(t, [
    new UsernameExistsException({}), challenge, new UserNotConfirmedException({}), {}, {}, {},
  ]);
  assert.equal((await post('SignUp', signUp)).ChallengeName, 'EMAIL_OTP');
  const pending = await post('InitiateAuth', begin);
  assert.equal(pending.ChallengeName, 'SIGN_UP');
  const resent = await post('ResendConfirmationCode', { Username: email });
  assert.equal(resent.ChallengeName, 'SIGN_UP');
  assert.notEqual(resent.Session, pending.Session);
  const result = await post('ConfirmSignUp', confirm(resent.Session));
  assert.equal(result.__type, 'AutoSignInUnavailable');
  assert.equal(f.writes.filter(k => k.startsWith('send#')).length, 3);
  assert.deepEqual(f.requests.map(r => r.operation), [
    'SignUpCommand', 'InitiateAuthCommand', 'InitiateAuthCommand', 'ResendConfirmationCodeCommand',
    'ResendConfirmationCodeCommand', 'ConfirmSignUpCommand',
  ]);
});

test('passkeys require an explicit server rollout before initiation or response', async t => {
  const f = fixture(t);
  const request = { ...begin, AuthParameters: { USERNAME: email, PREFERRED_CHALLENGE: 'WEB_AUTHN' } };
  const response = { ...answer('unused'), ChallengeName: 'WEB_AUTHN' };
  assert.equal((await post('InitiateAuth', request)).__type, 'PasskeyUnavailable');
  assert.equal((await post('RespondToAuthChallenge', response)).__type, 'PasskeyUnavailable');
  assert.equal(f.requests.length, 0);
});

test('passkeys expose only credential options and never cause an email fallback', async t => {
  process.env.PASSKEYS_ENABLED = 'true';
  t.after(() => { process.env.PASSKEYS_ENABLED = 'false'; });
  const opts = JSON.stringify({ rpId: 'heytim.ai' });
  const f = fixture(t, [
    new UserNotConfirmedException({}), { ChallengeName: 'SELECT_CHALLENGE' },
    { ChallengeName: 'WEB_AUTHN', Session: 'upstream-session',
      ChallengeParameters: { CREDENTIAL_REQUEST_OPTIONS: opts, secret: 'private-error' } },
    { AuthenticationResult: tokens },
  ]);
  const passkey = { ...begin, AuthParameters: { USERNAME: email, PREFERRED_CHALLENGE: 'WEB_AUTHN' } };
  assert.equal((await post('InitiateAuth', passkey)).status, 400);
  assert.equal((await post('InitiateAuth', passkey)).status, 400);
  const first = await post('InitiateAuth', passkey);
  assert.deepEqual(first.ChallengeParameters, { CREDENTIAL_REQUEST_OPTIONS: opts });
  const result = await post('RespondToAuthChallenge', {
    ChallengeName: first.ChallengeName, Session: first.Session,
    ChallengeResponses: { CREDENTIAL: '{}', USERNAME: email },
  });
  assert.deepEqual(result.AuthenticationResult, tokens);
  assert.equal(f.requests[3].ChallengeResponses.CREDENTIAL, '{}');
  assert.equal(f.writes.filter(k => k.startsWith('passkey#')).length, 1);
  assert.equal(f.writes.filter(k => k.startsWith('send#')).length, 0);
});

test('refresh and revoke use the confidential client with an independent IP budget', async t => {
  const f = fixture(t, [{ AuthenticationResult: tokens }, {}]);
  f.blocked = 'ip';
  const request = { ClientId: 'ignored', ClientSecret: 'ignored', RefreshToken: 'old-token' };
  assert.equal((await post('GetTokensFromRefreshToken', request)).status, 200);
  assert.equal((await post('RevokeToken', { Token: 'old-token' })).status, 200);
  const privateClient = { ClientId: 'private-client', ClientSecret: secret };
  assert.deepEqual(f.requests, [
    { ...privateClient, operation: 'GetTokensFromRefreshTokenCommand', RefreshToken: 'old-token' },
    { ...privateClient, operation: 'RevokeTokenCommand', Token: 'old-token' },
  ]);
  assert.ok(f.writes.every(key => key.startsWith('token#')));
});

test('wrong codes can be retried and failures never expose raw provider details', async t => {
  const f = fixture(t, [
    challenge, new CodeMismatchException({ message: 'private-error' }), { AuthenticationResult: tokens },
    new NotAuthorizedException({ message: 'private-error' }), new Error('private-error'),
  ]);
  const { Session } = await post('InitiateAuth', begin);
  assert.equal((await post('RespondToAuthChallenge', answer(Session))).__type, 'CodeMismatchException');
  assert.equal((await post('RespondToAuthChallenge', answer(Session))).status, 200);
  const request = { RefreshToken: 'refresh' };
  assert.equal((await post('GetTokensFromRefreshToken', request)).__type, 'NotAuthorizedException');
  assert.equal((await post('GetTokensFromRefreshToken', request)).status, 503);
  assert.equal(f.writes.filter(k => k.startsWith('verify#')).length, 2);
});
