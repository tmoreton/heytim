import { Duration, type Stack } from 'aws-cdk-lib';
import {
  Alarm, ComparisonOperator, type IAlarmAction, MathExpression, Metric, TreatMissingData,
} from 'aws-cdk-lib/aws-cloudwatch';
import { CfnWebACL, CfnWebACLAssociation } from 'aws-cdk-lib/aws-wafv2';

type AuthProtectionResources = {
  stack: Stack;
  userPoolArn: string;
  userPoolId: string;
  /** The public Apple client first, followed by any confidential clients. */
  clientIds: string[];
  alarmAction: IAlarmAction;
  aclName?: string;
  disableDirectAuth?: boolean;
};

const visibility = (metricName: string): CfnWebACL.VisibilityConfigProperty => ({
  metricName, cloudWatchMetricsEnabled: true, sampledRequestsEnabled: false,
});

const operation = (name: string): CfnWebACL.StatementProperty => ({
  byteMatchStatement: {
    // CDK passes SingleHeader through to CloudFormation as raw JSON.
    fieldToMatch: { singleHeader: { Name: 'x-amz-target' } },
    positionalConstraint: 'EXACTLY',
    searchString: `AWSCognitoIdentityProviderService.${name}`,
    textTransformations: [{ priority: 0, type: 'NONE' }],
  },
});

const jsonValue = (path: string, value: string): CfnWebACL.StatementProperty => ({
  byteMatchStatement: {
    fieldToMatch: {
      jsonBody: {
        matchPattern: { includedPaths: [path] }, matchScope: 'VALUE',
        invalidFallbackBehavior: 'MATCH', oversizeHandling: 'MATCH',
      },
    },
    positionalConstraint: 'EXACTLY',
    searchString: value,
    textTransformations: [{ priority: 0, type: 'NONE' }],
  },
});

export function addAuthProtection({
  stack, userPoolArn, userPoolId, clientIds, alarmAction, aclName = 'HeyTimAuth', disableDirectAuth = false,
}: AuthProtectionResources) {
  if (!clientIds[0]) throw new Error('HeyTim auth protection needs a public client ID.');

  // Cognito sees the proxy's outbound IP on confidential-client calls. The proxy
  // enforces its own per-caller limits before it contacts Cognito.
  const direct = (...matches: CfnWebACL.StatementProperty[]): CfnWebACL.StatementProperty => {
    if (clientIds.length > 1) matches.unshift(jsonValue('/ClientId', clientIds[0]));
    return matches.length === 1 ? matches[0] : { andStatement: { statements: matches } };
  };
  const rateRule = (
    name: string, priority: number, limit: number, scopeDownStatement: CfnWebACL.StatementProperty,
    aggregateKeyType: 'IP' | 'CONSTANT' = 'IP',
  ): CfnWebACL.RuleProperty => ({
    name, priority, action: { block: {} }, visibilityConfig: visibility(name),
    statement: {
      rateBasedStatement: {
        aggregateKeyType, evaluationWindowSec: 60, limit, scopeDownStatement,
      },
    },
  });
  const challenges = direct(operation('RespondToAuthChallenge'));
  const rules = [
    // Refresh requests also use InitiateAuth. Match only the actual flow field.
    rateRule('SignInStarts', 0, 10, direct(operation('InitiateAuth'), jsonValue('/AuthFlow', 'USER_AUTH'))),
    // Includes both selecting a challenge and submitting a code.
    rateRule('SignInResponses', 1, 20, challenges),
    // Count only traffic surviving the IP limits. This beta-wide circuit breaker
    // may briefly block legitimate responses during a distributed attack.
    rateRule('SignInResponseBurst', 2, 90, challenges, 'CONSTANT'),
  ];
  if (disableDirectAuth) {
    // Removing USER_AUTH from the public client does not disable sign-up APIs.
    rules.push({
      name: 'BlockDirectSignUp', priority: 3, action: { block: {} },
      visibilityConfig: visibility('BlockDirectSignUp'),
      statement: direct({
        orStatement: { statements: ['SignUp', 'ConfirmSignUp', 'ResendConfirmationCode'].map(operation) },
      }),
    });
  }
  const acl = new CfnWebACL(stack, 'AuthWebAcl', {
    name: aclName, scope: 'REGIONAL', defaultAction: { allow: {} },
    visibilityConfig: visibility(aclName), rules,
  });
  const association = new CfnWebACLAssociation(stack, 'AuthWebAclAssociation', {
    resourceArn: userPoolArn, webAclArn: acl.attrArn,
  });

  const period = Duration.minutes(1);
  const usingMetrics: Record<string, Metric> = {};
  const failures = clientIds.map((clientId, index) => {
    // Cognito records a 1 on token issuance and a 0 on failure or throttle.
    const signIns = new Metric({
      namespace: 'AWS/Cognito', metricName: 'SignInSuccesses', period,
      dimensionsMap: { UserPool: userPoolId, UserPoolClient: clientId },
    });
    usingMetrics[`requests${index}`] = signIns.with({ statistic: 'SampleCount' });
    usingMetrics[`successes${index}`] = signIns.with({ statistic: 'Sum' });
    return `(requests${index} - successes${index})`;
  });
  const alarm = (id: string, metric: Metric | MathExpression, threshold: number, alarmDescription: string) => {
    const resource = new Alarm(stack, id, {
      metric, alarmDescription, threshold, evaluationPeriods: 1,
      comparisonOperator: ComparisonOperator.GREATER_THAN_OR_EQUAL_TO_THRESHOLD,
      treatMissingData: TreatMissingData.NOT_BREACHING,
    });
    resource.addAlarmAction(alarmAction);
    return resource;
  };
  const failureAlarm = alarm('SignInFailureAlarm', new MathExpression({
    expression: failures.join(' + '), usingMetrics, period, label: 'Failed sign-in requests',
  }), 10, 'HeyTim recorded at least 10 failed Cognito authentication requests in one minute.');
  const blockedAlarm = alarm('SignInBlockedAlarm', new Metric({
    namespace: 'AWS/WAFV2', metricName: 'BlockedRequests', period, statistic: 'Sum',
    dimensionsMap: { WebACL: aclName, Rule: 'ALL', Region: stack.region },
  }), 1, 'AWS WAF blocked public HeyTim authentication traffic. Check the sign-in rules and client rollout.');
  return { acl, association, failureAlarm, blockedAlarm };
}
