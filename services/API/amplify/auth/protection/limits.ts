import { createHash } from 'node:crypto';

import { ConditionalCheckFailedException, TransactionCanceledException } from '@aws-sdk/client-dynamodb';
import {
  type DynamoDBDocumentClient, TransactWriteCommand, UpdateCommand, type UpdateCommandInput,
} from '@aws-sdk/lib-dynamodb';

const minute = 60_000;
const accountWindow = 15 * minute;
type Reservation = UpdateCommandInput & { UpdateExpression: string };

const key = (scope: string, value: string) => ({
  id: `${scope}#${createHash('sha256').update(value).digest('hex')}`,
});

export class RateLimited extends Error {
  constructor() {
    super('Please wait before trying again.');
    this.name = 'RateLimited';
  }
}

// Each right-hand side sees the item before this atomic update. Keep the last
// N accepted timestamps, newest first. TTL is cleanup only, never enforcement.
function rollingWindow(
  table: string, id: { id: string }, now: number, count: number, window: number, spacing = 0,
) {
  const oldest = `t${count - 1}`;
  const shift = Array.from({ length: count - 1 }, (_, index) =>
    `t${index + 1} = if_not_exists(t${index}, :empty)`);
  return {
    TableName: table,
    Key: id,
    ConditionExpression: `(attribute_not_exists(${oldest}) OR ${oldest} <= :cutoff) AND `
      + '(attribute_not_exists(t0) OR t0 <= :latest)',
    UpdateExpression: `SET t0 = :now, ${shift.join(', ')}, expiresAt = :ttl`,
    ExpressionAttributeValues: {
      ':empty': -window,
      ':cutoff': now - window,
      ':latest': now - spacing,
      ':now': now,
      ':ttl': Math.ceil((now + window) / 1000),
    },
  };
}

export class AuthLimits {
  constructor(
    private readonly db: DynamoDBDocumentClient,
    private readonly tableName: string,
    private readonly now: () => number = Date.now,
  ) {}

  private async reserve(update: Reservation, paired?: Reservation): Promise<void> {
    try {
      if (paired) {
        await this.db.send(new TransactWriteCommand({
          TransactItems: [{ Update: update }, { Update: paired }],
        }));
      } else {
        await this.db.send(new UpdateCommand(update));
      }
    } catch (error) {
      if (error instanceof ConditionalCheckFailedException ||
        (error instanceof TransactionCanceledException &&
          error.CancellationReasons?.some(reason => reason.Code === 'ConditionalCheckFailed'))) {
        throw new RateLimited();
      }
      throw error;
    }
  }

  reserveIp(ip: string): Promise<void> {
    return this.reserve(rollingWindow(
      this.tableName, key('ip', ip.trim().toLowerCase()), this.now(), 30, minute,
    ));
  }

  // A burst of unauthenticated sign-ins must not prevent session renewal.
  reserveTokenIp(ip: string): Promise<void> {
    return this.reserve(rollingWindow(
      this.tableName, key('token', ip.trim().toLowerCase()), this.now(), 60, minute,
    ));
  }

  reserveSend(email: string, scope: 'send' | 'delivery' = 'send'): Promise<void> {
    return this.reserve(rollingWindow(
      this.tableName, key(scope, email.trim().toLowerCase()), this.now(), 3, accountWindow, 30_000,
    ));
  }

  reserveCheck(email: string, challengeId: string, scope: 'verify' | 'passkey' = 'verify'): Promise<void> {
    const now = this.now();
    const account = rollingWindow(
      this.tableName, key(scope, email.trim().toLowerCase()), now, 10, accountWindow,
    );
    // A rejected challenge must not consume an account slot or vice versa.
    return this.reserve(account, {
      TableName: this.tableName,
      Key: key('challenge', challengeId),
      ConditionExpression: 'attribute_not_exists(attempts) OR attempts < :limit',
      UpdateExpression: 'SET expiresAt = :ttl ADD attempts :one',
      ExpressionAttributeValues: {
        ':limit': 5, ':one': 1, ':ttl': Math.ceil((now + accountWindow) / 1000),
      },
    });
  }
}
