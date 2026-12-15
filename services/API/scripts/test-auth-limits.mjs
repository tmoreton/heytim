import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { test } from 'node:test';

import {
  ConditionalCheckFailedException, CreateTableCommand, DeleteTableCommand, DynamoDBClient,
  TransactionCanceledException,
} from '@aws-sdk/client-dynamodb';
import { DynamoDBDocumentClient, TransactWriteCommand, UpdateCommand } from '@aws-sdk/lib-dynamodb';

import { AuthLimits, RateLimited } from '../amplify/auth/protection/limits.ts';

const email = 'reader+test@example.org';
const ip = '192.0.2.27';
const start = 1_800_000_000_012;

test('requests contain only scoped hashes and timestamps, with a single transaction for both check limits', async () => {
  const calls = [];
  const db = { send: async (command) => calls.push(command) };
  const limits = new AuthLimits(db, 'AuthTable', () => start);
  await limits.reserveSend(email);
  await limits.reserveSend(` ${email.toUpperCase()} `);
  await limits.reserveSend('reader@example.org');
  await limits.reserveIp(ip);
  await limits.reserveCheck(email, 'private-challenge');

  const [first, same, other, ipRequest, check] = calls;
  assert.ok(first instanceof UpdateCommand);
  assert.deepEqual(first.input, same.input);
  assert.notDeepEqual(first.input.Key, other.input.Key);
  assert.ok(check instanceof TransactWriteCommand);
  const [account, challenge] = check.input.TransactItems.map(item => item.Update);
  const operations = [first.input, ipRequest.input, account, challenge];
  for (const op of operations) {
    assert.equal(op.TableName, 'AuthTable');
    assert.match(op.Key.id, /^[a-z]+#[a-f0-9]{64}$/);
    assert.ok(op.ExpressionAttributeValues[':ttl'] > start / 1000);
  }
  const body = JSON.stringify(operations);
  for (const raw of [email, ip, 'private-challenge']) assert.ok(!body.includes(raw));
  assert.notDeepEqual(first.input.Key, account.Key);
  assert.equal(first.input.ExpressionAttributeValues[':latest'], start - 30_000);
  assert.equal(first.input.ExpressionAttributeValues[':cutoff'], start - 900_000);
  assert.match(first.input.ConditionExpression, /t2 <= :cutoff/);
  assert.equal(ipRequest.input.ExpressionAttributeValues[':cutoff'], start - 60_000);
  assert.match(ipRequest.input.ConditionExpression, /t29 <= :cutoff/);
  assert.equal(account.ExpressionAttributeValues[':cutoff'], start - 900_000);
  assert.match(account.ConditionExpression, /t9 <= :cutoff/);
  assert.equal(challenge.ExpressionAttributeValues[':limit'], 5);
});

test('only failed conditions produce rate limit errors', async () => {
  const limited = new ConditionalCheckFailedException({ $metadata: {}, message: 'too soon' });
  const canceled = (code) => new TransactionCanceledException({
    $metadata: {}, message: 'cancelled', CancellationReasons: [{ Code: 'None' }, { Code: code }],
  });
  let failure = limited;
  const limits = new AuthLimits({ send: async () => { throw failure; } }, 'AuthTable');
  await assert.rejects(limits.reserveSend(email), RateLimited);
  failure = canceled('ConditionalCheckFailed');
  await assert.rejects(limits.reserveCheck(email, 'pending'), RateLimited);
  failure = canceled('TransactionConflict');
  await assert.rejects(limits.reserveCheck(email, 'pending'), error => error === failure);
  failure = new Error('Storage unavailable');
  await assert.rejects(limits.reserveIp(ip), error => error === failure);
});

// Set HEYTIM_DYNAMODB_LOCAL_PORT to run against a local DynamoDB emulator.
const port = process.env.HEYTIM_DYNAMODB_LOCAL_PORT;
test('DynamoDB enforces exact rolling limits, cooldowns and atomic concurrent reservations',
  { skip: !port }, async (t) => {
    assert.match(port, /^\d{1,5}$/);
    const raw = new DynamoDBClient({
      region: 'us-east-1',
      endpoint: `http://127.0.0.1:${port}`,
      credentials: { accessKeyId: 'localtest', secretAccessKey: 'localtest' },
    });
    const db = DynamoDBDocumentClient.from(raw);
    const table = `AuthLimitTest-${randomUUID()}`;
    await raw.send(new CreateTableCommand({
      TableName: table,
      KeySchema: [{ AttributeName: 'id', KeyType: 'HASH' }],
      AttributeDefinitions: [{ AttributeName: 'id', AttributeType: 'S' }],
      BillingMode: 'PAY_PER_REQUEST',
    }));
    t.after(async () => {
      await raw.send(new DeleteTableCommand({ TableName: table }));
      raw.destroy();
    });
    let now = start;
    const limits = new AuthLimits(db, table, () => now);
    async function burst(count, reserve) {
      const results = await Promise.allSettled(Array.from({ length: count }, reserve));
      for (const result of results) {
        if (result.status === 'rejected' && !(result.reason instanceof RateLimited)) throw result.reason;
      }
      return results.filter(result => result.status === 'fulfilled').length;
    }
    assert.equal(await burst(20, () => limits.reserveSend(email)), 1);
    now = start + 29_999;
    await assert.rejects(limits.reserveSend(` ${email.toUpperCase()} `), RateLimited);
    now = start + 30_000;
    await limits.reserveSend(email);
    now = start + 60_000;
    await limits.reserveSend(email);
    now = start + 899_999;
    await assert.rejects(limits.reserveSend(email), RateLimited);
    await limits.reserveSend('different@example.org');
    now = start + 900_000;
    await limits.reserveSend(email);

    assert.equal(await burst(40, () => limits.reserveIp(ip)), 30);
    assert.equal(await burst(63, () => limits.reserveTokenIp(ip)), 60);
    now += 59_999;
    await assert.rejects(limits.reserveIp(ip), RateLimited);
    now += 1;
    await limits.reserveIp(ip);

    assert.equal(await burst(10, () => limits.reserveCheck(email, 'first')), 5);
    assert.equal(await burst(10, () => limits.reserveCheck(email, 'second')), 5);
    await limits.reserveCheck(email, 'passkey-attempt', 'passkey');
    now += 899_999;
    await assert.rejects(limits.reserveCheck(email.toUpperCase(), 'third'), RateLimited);
    now += 1;
    await assert.rejects(limits.reserveCheck(email, 'first'), RateLimited);
    assert.equal(await burst(10, () => limits.reserveCheck(email, 'third')), 5);
  });
