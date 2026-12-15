import { DynamoDBClient } from '@aws-sdk/client-dynamodb';
import { DynamoDBDocumentClient } from '@aws-sdk/lib-dynamodb';
import type { CustomMessageTriggerHandler } from 'aws-lambda';

import { AuthLimits } from '../protection/limits';

const db = DynamoDBDocumentClient.from(new DynamoDBClient({ maxAttempts: 1 }));
const protectedEvents = new Set([
  'CustomMessage_Authentication', 'CustomMessage_SignUp', 'CustomMessage_ResendCode',
]);

// Also guard messages from older builds when Cognito emits this trigger.
// Use a separate counter for actual deliveries across *both* app clients.
// Do not edit the email template or record the invocation payload.
export const handler: CustomMessageTriggerHandler = async event => {
  if (!protectedEvents.has(event.triggerSource)) return event;
  const recipient = event.request.userAttributes.email?.trim();
  const table = process.env.AUTH_TABLE_NAME;
  try {
    if (!recipient || !table) throw new Error();
    await new AuthLimits(db, table).reserveSend(recipient, 'delivery');
  } catch {
    throw new Error('Unable to send a code right now. Please wait and try again.');
  }
  return event;
};
