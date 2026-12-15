import { createHash, createHmac, randomBytes } from 'node:crypto';
import { isIP } from 'node:net';

import {
  CognitoIdentityProviderClient, CognitoIdentityProviderServiceException,
  ConfirmSignUpCommand, DescribeUserPoolClientCommand, GetTokensFromRefreshTokenCommand,
  InitiateAuthCommand, ResendConfirmationCodeCommand, RespondToAuthChallengeCommand,
  RevokeTokenCommand, SignUpCommand, UserNotConfirmedException, UsernameExistsException,
  UserNotFoundException, type AuthenticationResultType,
} from '@aws-sdk/client-cognito-identity-provider';
import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { DeleteCommand, DynamoDBDocumentClient, GetCommand, PutCommand } from '@aws-sdk/lib-dynamodb';
import type { APIGatewayProxyEventV2, APIGatewayProxyStructuredResultV2 } from 'aws-lambda';

import { AuthLimits, RateLimited } from './limits';

const table = process.env.AUTH_TABLE_NAME;
const clientId = process.env.AUTH_CLIENT_ID;
const userPoolId = process.env.AUTH_USER_POOL_ID;
const db = DynamoDBDocumentClient.from(new DynamoDBClient({}));
// Retrying a non-idempotent operation can dispatch another code or check a guess twice.
const cognito = new CognitoIdentityProviderClient({ maxAttempts: 1 });
const operations = new Set([
  'SignUp', 'InitiateAuth', 'ResendConfirmationCode', 'ConfirmSignUp',
  'RespondToAuthChallenge', 'GetTokensFromRefreshToken', 'RevokeToken',
]);
type Fields = Record<string, unknown>;
type Challenge = 'SIGN_UP' | 'EMAIL_OTP' | 'WEB_AUTHN';
const digest = (value: string) => createHash('sha256').update(value).digest('hex');
const epoch = () => Math.floor(Date.now() / 1000);
let cachedSecret: { value: string; expiresAt: number } | undefined;

async function secret(): Promise<string> {
  if (!cachedSecret || cachedSecret.expiresAt <= epoch()) {
    const { UserPoolClient } = await cognito.send(new DescribeUserPoolClientCommand({
      UserPoolId: userPoolId, ClientId: clientId,
    }));
    if (!UserPoolClient?.ClientSecret) throw new Error('Sign-in unavailable');
    cachedSecret = { value: UserPoolClient.ClientSecret, expiresAt: epoch() + 300 };
  }
  return cachedSecret.value;
}

const failures = {
  InvalidParameterException: 'Check the sign-in details and try again.',
  UserLambdaValidationException: 'A valid invitation is required to create an account.',
  CodeMismatchException: 'Check your code and try again.',
  ExpiredCodeException: 'This sign-in request expired. Please start again.',
  AutoSignInUnavailable: 'Your email is confirmed. Request a new code to sign in.',
  NotAuthorizedException: 'Sign-in could not be completed. Please try again.',
  PasskeyUnavailable: 'Passkey sign-in is unavailable. Please try another method.',
  TooManyRequestsException: 'Please wait before trying again.',
  ServiceUnavailable: 'Sign-in is temporarily unavailable. Please try again.',
};
class Rejected extends Error {
  constructor(readonly type: keyof typeof failures = 'InvalidParameterException') {
    super(failures[type]);
  }
}

function reply(statusCode: number, body: unknown): APIGatewayProxyStructuredResultV2 {
  return {
    statusCode,
    headers: { 'content-type': 'application/json', 'cache-control': 'no-store' },
    body: JSON.stringify(body),
  };
}

function failure(error: unknown) {
  let type: keyof typeof failures = 'ServiceUnavailable';
  if (error instanceof Rejected) type = error.type;
  if (error instanceof RateLimited) type = 'TooManyRequestsException';
  if (error instanceof CognitoIdentityProviderServiceException) {
    switch (error.name) {
      case 'LimitExceededException':
      case 'TooManyRequestsException': type = 'TooManyRequestsException'; break;
      case 'CodeMismatchException':
      case 'ExpiredCodeException':
      case 'UserLambdaValidationException': type = error.name; break;
      case 'InvalidParameterException':
      case 'NotAuthorizedException':
      case 'RefreshTokenReuseException':
      case 'UserNotFoundException':
      case 'UserNotConfirmedException': type = 'NotAuthorizedException'; break;
    }
  }
  const status = type === 'TooManyRequestsException' ? 429 : type === 'ServiceUnavailable' ? 503 : 400;
  return reply(status, { __type: type, message: failures[type] });
}

function fields(input: unknown): Fields {
  if (!input || typeof input !== 'object' || Array.isArray(input)) throw new Rejected();
  return input as Fields;
}

function text(value: unknown, max: number): string {
  if (typeof value !== 'string' || !value || value.length > max) throw new Rejected();
  return value;
}

function email(value: unknown): string {
  const address = text(value, 256).trim().toLowerCase();
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(address) || address.length > 128) throw new Rejected();
  return address;
}

function code(value: unknown, digits: number): string {
  const result = text(value, digits);
  if (result.length !== digits || !/^\d+$/.test(result)) throw new Rejected();
  return result;
}

function tokens(result?: AuthenticationResultType) {
  if (!result?.AccessToken || !result.IdToken) throw new Rejected('NotAuthorizedException');
  const { AccessToken, IdToken, ExpiresIn, RefreshToken, TokenType } = result;
  return { AuthenticationResult: { AccessToken, IdToken, ExpiresIn, RefreshToken, TokenType } };
}

// Only the server sees Cognito sessions. Handles are random, bound to method
// and account, and expire independently of DynamoDB's asynchronous TTL sweeps.
async function pending(address: string, kind: Challenge, session?: string, options?: string) {
  const handle = randomBytes(32).toString('base64url');
  await db.send(new PutCommand({
    TableName: table,
    Item: {
      id: 'pending#' + digest(handle), account: digest(address), kind,
      session: session ?? null, expiresAt: epoch() + 180,
    },
    ConditionExpression: 'attribute_not_exists(id)',
  }));
  return {
    ChallengeName: kind, Session: handle,
    ...(options ? { ChallengeParameters: { CREDENTIAL_REQUEST_OPTIONS: options } } : {}),
  };
}

async function lookup(value: unknown, address: string, kind: Challenge) {
  const handle = text(value, 43);
  if (!/^[a-zA-Z0-9_-]{43}$/.test(handle)) throw new Rejected();
  const key = { id: 'pending#' + digest(handle) };
  const { Item } = await db.send(new GetCommand({ TableName: table, Key: key, ConsistentRead: true }));
  if (!Item || Item.kind !== kind || Item.account !== digest(address)
    || typeof Item.expiresAt !== 'number' || Item.expiresAt <= epoch()) {
    throw new Rejected('ExpiredCodeException');
  }
  return {
    handle, session: typeof Item.session === 'string' ? Item.session : undefined,
    consume: () => db.send(new DeleteCommand({
      TableName: table, Key: key, ConditionExpression: 'attribute_exists(id)',
    })),
  };
}

async function authenticate(operation: string, body: Fields, limits: AuthLimits) {
  const ClientSecret = await secret();
  const client = { ClientId: clientId, ClientSecret };
  if (operation === 'GetTokensFromRefreshToken') {
    const result = await cognito.send(new GetTokensFromRefreshTokenCommand({
      ...client, RefreshToken: text(body.RefreshToken, 16_384),
    }));
    return tokens(result.AuthenticationResult);
  }
  if (operation === 'RevokeToken') {
    await cognito.send(new RevokeTokenCommand({ ...client, Token: text(body.Token, 16_384) }));
    return {};
  }

  const initiating = operation === 'InitiateAuth';
  const responding = operation === 'RespondToAuthChallenge';
  const auth = initiating ? fields(body.AuthParameters)
    : responding ? fields(body.ChallengeResponses) : undefined;
  const address = email(auth ? auth.USERNAME : body.Username);
  const hash = createHmac('sha256', ClientSecret).update(address + clientId).digest('base64');
  const signUp = { ClientId: clientId, Username: address, SecretHash: hash };
  const identity = { USERNAME: address, SECRET_HASH: hash };

  if (responding && auth) {
    const kind = body.ChallengeName;
    if (kind !== 'WEB_AUTHN' && kind !== 'EMAIL_OTP') throw new Rejected();
    if (kind === 'WEB_AUTHN' && process.env.PASSKEYS_ENABLED !== 'true') throw new Rejected('PasskeyUnavailable');
    const answer: Record<string, string> = kind === 'WEB_AUTHN'
      ? { CREDENTIAL: text(auth.CREDENTIAL, 32_768) } : { EMAIL_OTP_CODE: code(auth.EMAIL_OTP_CODE, 8) };
    const challenge = await lookup(body.Session, address, kind);
    // Exhausted email budgets must not lock out an enrolled passkey.
    await limits.reserveCheck(address, challenge.handle, kind === 'WEB_AUTHN' ? 'passkey' : 'verify');
    if (!challenge.session) throw new Rejected('CodeMismatchException');
    const result = await cognito.send(new RespondToAuthChallengeCommand({
      ClientId: clientId, Session: challenge.session, ChallengeName: kind,
      ChallengeResponses: { ...identity, ...answer },
    }));
    const response = tokens(result.AuthenticationResult);
    await challenge.consume();
    return response;
  }
  if (operation === 'ConfirmSignUp') {
    const ConfirmationCode = code(body.ConfirmationCode, 6);
    const challenge = await lookup(body.Session, address, 'SIGN_UP');
    await limits.reserveCheck(address, challenge.handle);
    const confirmed = await cognito.send(new ConfirmSignUpCommand({
      ...signUp, ConfirmationCode, Session: challenge.session,
    }));
    await challenge.consume();
    if (!confirmed.Session) throw new Rejected('AutoSignInUnavailable');
    try {
      const result = await cognito.send(new InitiateAuthCommand({
        ClientId: clientId, AuthFlow: 'USER_AUTH', AuthParameters: identity, Session: confirmed.Session,
      }));
      return tokens(result.AuthenticationResult);
    } catch {
      throw new Rejected('AutoSignInUnavailable');
    }
  }

  const preferred = initiating ? auth?.PREFERRED_CHALLENGE : 'EMAIL_OTP';
  if (initiating && body.AuthFlow !== 'USER_AUTH') throw new Rejected();
  if (preferred !== 'EMAIL_OTP' && preferred !== 'WEB_AUTHN') throw new Rejected();
  if (preferred === 'WEB_AUTHN' && process.env.PASSKEYS_ENABLED !== 'true') throw new Rejected('PasskeyUnavailable');
  if (operation === 'SignUp') {
    const metadata = fields(body.ClientMetadata);
    const inviteKind = text(metadata.inviteKind, 16);
    const inviteToken = text(metadata.inviteToken, 128).trim();
    if (!inviteToken || !['bot', 'chat', 'group', 'skill'].includes(inviteKind)) throw new Rejected();
    await limits.reserveSend(address);
    try {
      const result = await cognito.send(new SignUpCommand({
        ...signUp, UserAttributes: [{ Name: 'email', Value: address }],
        ClientMetadata: { inviteKind, inviteToken },
      }));
      return pending(address, 'SIGN_UP', result.Session);
    } catch (error) {
      if (!(error instanceof UsernameExistsException)) throw error;
      // Existing invitees continue with the same reservation, never a second send.
    }
  } else if (preferred === 'EMAIL_OTP') {
    await limits.reserveSend(address);
  }
  if (operation !== 'ResendConfirmationCode') {
    try {
      const result = await cognito.send(new InitiateAuthCommand({
        ClientId: clientId, AuthFlow: 'USER_AUTH',
        AuthParameters: { ...identity, PREFERRED_CHALLENGE: preferred },
      }));
      const options = result.ChallengeParameters?.CREDENTIAL_REQUEST_OPTIONS;
      if (result.ChallengeName !== preferred || !result.Session || (preferred === 'WEB_AUTHN' && !options)) {
        throw new Rejected(preferred === 'WEB_AUTHN' ? 'PasskeyUnavailable' : 'NotAuthorizedException');
      }
      return pending(address, preferred, result.Session, preferred === 'WEB_AUTHN' ? options : undefined);
    } catch (error) {
      if (preferred === 'WEB_AUTHN') throw error;
      if (error instanceof UserNotFoundException) return pending(address, 'EMAIL_OTP');
      if (!(error instanceof UserNotConfirmedException)) throw error;
    }
  }
  await cognito.send(new ResendConfirmationCodeCommand(signUp));
  return pending(address, 'SIGN_UP');
}

export async function handler(event: APIGatewayProxyEventV2): Promise<APIGatewayProxyStructuredResultV2> {
  try {
    if (!clientId || !table || !userPoolId) throw new Rejected('ServiceUnavailable');
    const operation = event.pathParameters?.operation;
    const http = event.requestContext?.http;
    if (!operation || !operations.has(operation) || http?.method !== 'POST' || !isIP(http.sourceIp)) {
      throw new Rejected();
    }
    if (!event.body || event.body.length > 65_536) throw new Rejected();
    const raw = event.isBase64Encoded ? Buffer.from(event.body, 'base64').toString('utf8') : event.body;
    let body: Fields;
    try { body = fields(JSON.parse(raw)); } catch { throw new Rejected(); }
    const limits = new AuthLimits(db, table);
    if (operation === 'GetTokensFromRefreshToken' || operation === 'RevokeToken') {
      await limits.reserveTokenIp(http.sourceIp);
    } else {
      await limits.reserveIp(http.sourceIp);
    }
    return reply(200, await authenticate(operation, body, limits));
  } catch (error) {
    return failure(error);
  }
}
