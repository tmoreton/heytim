import path from 'node:path';
import { Duration, type Stack } from 'aws-cdk-lib';
import { CfnUserPoolClient } from 'aws-cdk-lib/aws-cognito';
import { AttributeType, BillingMode, Table } from 'aws-cdk-lib/aws-dynamodb';
import { PolicyStatement } from 'aws-cdk-lib/aws-iam';
import { Runtime } from 'aws-cdk-lib/aws-lambda';
import { NodejsFunction } from 'aws-cdk-lib/aws-lambda-nodejs';
import { LogGroup, RetentionDays } from 'aws-cdk-lib/aws-logs';

// Change to 'enforced' only after signed Apple builds have migrated. Redeploy
// the standalone ACL with the new outputs to close direct sign-up operations.
export const signInPolicy: { mode: 'transition' | 'enforced'; passkeysEnabled: boolean } = {
  mode: 'transition',
  passkeysEnabled: false,
};

export function createAuthState(stack: Stack) {
  return new Table(stack, 'SignInState', {
    partitionKey: { name: 'id', type: AttributeType.STRING },
    timeToLiveAttribute: 'expiresAt',
    billingMode: BillingMode.PAY_PER_REQUEST,
  });
}

export function addProtectedSignIn(stack: Stack, userPoolId: string, state: Table) {
  const client = new CfnUserPoolClient(stack, 'ProtectedSignInClient', {
    userPoolId,
    clientName: 'HeyTimServer',
    generateSecret: true,
    explicitAuthFlows: ['ALLOW_USER_AUTH', 'ALLOW_REFRESH_TOKEN_AUTH'],
    authSessionValidity: 3,
    refreshTokenValidity: 30,
    enableTokenRevocation: true,
    preventUserExistenceErrors: 'ENABLED',
    supportedIdentityProviders: ['COGNITO'],
    allowedOAuthFlowsUserPoolClient: false,
  });
  const gateway = new NodejsFunction(stack, 'ProtectedSignIn', {
    entry: path.resolve('amplify/auth/protection/handler.ts'),
    handler: 'handler',
    runtime: Runtime.NODEJS_22_X,
    timeout: Duration.seconds(15),
    memorySize: 256,
    bundling: { minify: true, externalModules: [] },
    logGroup: new LogGroup(stack, 'ProtectedSignInLogs', { retention: RetentionDays.TWO_WEEKS }),
    environment: {
      AUTH_TABLE_NAME: state.tableName,
      AUTH_USER_POOL_ID: userPoolId,
      AUTH_CLIENT_ID: client.ref,
      PASSKEYS_ENABLED: String(signInPolicy.passkeysEnabled),
    },
  });
  // Cognito generates the secret. Only the server retrieves it at runtime.
  gateway.addToRolePolicy(new PolicyStatement({
    actions: ['cognito-idp:DescribeUserPoolClient'],
    resources: [stack.formatArn({ service: 'cognito-idp', resource: 'userpool', resourceName: userPoolId })],
  }));
  state.grant(gateway, 'dynamodb:GetItem', 'dynamodb:UpdateItem', 'dynamodb:PutItem', 'dynamodb:DeleteItem');
  return { clientId: client.ref, gateway };
}
