const test = require('node:test');
const assert = require('node:assert/strict');
const handler = require('./handler');

const VALID_TOKEN = 'a'.repeat(64);
const VALID_TOKEN_2 = 'b'.repeat(64);

function makeFakeDynamo(initialItems = []) {
    const store = new Map(initialItems.map((i) => [i.pushToken, { ...i }]));
    const calls = { put: [], update: [], delete: [], scan: [], get: [] };
    const client = {
        put(params) {
            calls.put.push(params);
            return {
                promise: async () => {
                    store.set(params.Item.pushToken, { ...params.Item });
                    return {};
                }
            };
        },
        get(params) {
            calls.get.push(params);
            return {
                promise: async () => ({ Item: store.get(params.Key.pushToken) })
            };
        },
        update(params) {
            calls.update.push(params);
            return {
                promise: async () => {
                    const key = params.Key.pushToken;
                    const existing = store.get(key);
                    if (params.ConditionExpression && !existing) {
                        const err = new Error('ConditionalCheckFailedException');
                        err.code = 'ConditionalCheckFailedException';
                        throw err;
                    }
                    const next = { ...(existing || {}), pushToken: key };
                    if (params.ExpressionAttributeValues) {
                        if (':now' in params.ExpressionAttributeValues && params.UpdateExpression.includes('lastPushTime')) {
                            next.lastPushTime = params.ExpressionAttributeValues[':now'];
                            next.wakeupCount = params.ExpressionAttributeValues[':count'];
                        }
                        if (':night' in params.ExpressionAttributeValues && params.UpdateExpression.includes('ackedNight')) {
                            next.ackedNight = params.ExpressionAttributeValues[':night'];
                            next.lastOutcome = params.ExpressionAttributeValues[':outcome'];
                        }
                        if (':kind' in params.ExpressionAttributeValues) {
                            next.kind = params.ExpressionAttributeValues[':kind'];
                            next.status = params.ExpressionAttributeValues[':status'];
                            next.deviceToken = params.ExpressionAttributeValues[':deviceToken'];
                            next.time = params.ExpressionAttributeValues[':time'];
                            next.timeZone = params.ExpressionAttributeValues[':timeZone'];
                        }
                    }
                    store.set(key, next);
                    return {};
                }
            };
        },
        delete(params) {
            calls.delete.push(params);
            return {
                promise: async () => {
                    store.delete(params.Key.pushToken);
                    return {};
                }
            };
        },
        scan(params) {
            calls.scan.push(params);
            return {
                promise: async () => {
                    const all = Array.from(store.values());
                    // Simulate 2-page pagination when > 1 item
                    if (!params.ExclusiveStartKey && all.length > 1) {
                        return { Items: [all[0]], LastEvaluatedKey: { pushToken: all[0].pushToken } };
                    }
                    if (params.ExclusiveStartKey) {
                        return { Items: all.slice(1) };
                    }
                    return { Items: all };
                }
            };
        }
    };
    return { store, calls, client };
}

test('rejects invalid / non-string / nightly#-prefixed pushTokens across all endpoints', async () => {
    const fake = makeFakeDynamo();
    handler._test.setClients({ dynamodbClient: fake.client });

    for (const badToken of [12345, null, '', 'nightly#' + VALID_TOKEN, 'not-hex!']) {
        const resWakeup = await handler.registerWakeUp({ body: JSON.stringify({ pushToken: badToken }) });
        assert.equal(resWakeup.statusCode, 400);

        const resUnreg = await handler.unregisterWakeUp({ body: JSON.stringify({ pushToken: badToken }) });
        assert.equal(resUnreg.statusCode, 400);

        const resNightly = await handler.registerNightly({
            body: JSON.stringify({ pushToken: badToken, time: '23:00', timeZone: 'America/Chicago' })
        });
        assert.equal(resNightly.statusCode, 400);

        const resAck = await handler.ackNightly({ body: JSON.stringify({ pushToken: badToken, outcome: 'charging' }) });
        assert.equal(resAck.statusCode, 400);
    }
    assert.equal(fake.store.size, 0);
});

test('returns 400 on malformed JSON or non-object body', async () => {
    const res1 = await handler.registerWakeUp({ body: '{bad json' });
    assert.equal(res1.statusCode, 400);

    const res2 = await handler.startLiveActivity({ body: 'null' });
    assert.equal(res2.statusCode, 400);

    const res3 = await handler.startLiveActivity({
        body: JSON.stringify({ pushToStartToken: VALID_TOKEN, attributes: null, contentState: [] })
    });
    assert.equal(res3.statusCode, 400);
});

test('sendWakeUps paginates scan, handles numeric 410 & DeviceTokenNotForTopic, and uses ConditionExpression', async () => {
    const now = Date.now();
    const fake = makeFakeDynamo([
        { pushToken: VALID_TOKEN, status: 'active', activityType: 'charging', startTime: now - 600_000, lastPushTime: 0, wakeupCount: 0 },
        { pushToken: VALID_TOKEN_2, status: 'active', activityType: 'charging', startTime: now - 600_000, lastPushTime: 0, wakeupCount: 0 }
    ]);

    const fakeApn = {
        async send(_notification, token) {
            if (token === VALID_TOKEN) {
                // Simulate concurrent unregister before update runs
                fake.store.delete(VALID_TOKEN);
                return { sent: [{ device: token }], failed: [] };
            }
            // Numeric 410 (matching @parse/node-apn) should delete the invalid token
            return { sent: [], failed: [{ device: token, status: 410, response: { reason: 'DeviceTokenNotForTopic' } }] };
        },
        shutdown() {}
    };

    handler._test.setClients({ dynamodbClient: fake.client, apnProviderInstance: fakeApn });
    const res = await handler.sendWakeUps();
    assert.equal(res.statusCode, 200);
    // Paginated scan ran twice
    assert.equal(fake.calls.scan.length, 2);
    // Unregistered row was NOT resurrected as a zombie straggler
    assert.equal(fake.store.has(VALID_TOKEN), false);
    // Invalid token (numeric 410) was deleted
    assert.equal(fake.store.has(VALID_TOKEN_2), false);
});

test('registerNightly preserves ackedNight on re-sync', async () => {
    const fake = makeFakeDynamo([
        {
            pushToken: 'nightly#' + VALID_TOKEN,
            kind: 'nightly',
            status: 'nightly',
            deviceToken: VALID_TOKEN,
            time: '23:00',
            timeZone: 'America/Chicago',
            ackedNight: '2026-12-13'
        }
    ]);
    handler._test.setClients({ dynamodbClient: fake.client });
    const res = await handler.registerNightly({
        body: JSON.stringify({ pushToken: VALID_TOKEN, time: '23:05', timeZone: 'America/Chicago' })
    });
    assert.equal(res.statusCode, 200);
    const updated = fake.store.get('nightly#' + VALID_TOKEN);
    assert.equal(updated.time, '23:05');
    assert.equal(updated.ackedNight, '2026-12-13');
});

test('nightlyAttemptDue handles valid timing and rejects corrupted rows', () => {
    const now = Date.parse('2026-12-13T05:00:00Z'); // 23:00 America/Chicago (CST, UTC-6)
    const due = handler._test.nightlyAttemptDue({ time: '23:00', timeZone: 'America/Chicago' }, now);
    assert.deepEqual(due, { night: '2026-12-12', attempt: 0 });
    assert.equal(handler._test.nightlyAttemptDue({ time: 'invalid', timeZone: 'America/Chicago' }, now), null);
});

test('registerWakeUp defers immediate first wakeup by one interval unless startAt is provided', async () => {
    const fake = makeFakeDynamo();
    const sentTokens = [];
    const fakeApn = {
        async send(_notification, token) {
            sentTokens.push(token);
            return { sent: [{ device: token }], failed: [] };
        },
        shutdown() {}
    };
    handler._test.setClients({ dynamodbClient: fake.client, apnProviderInstance: fakeApn });

    // Without startAt: lastPushTime is seeded to now so an immediate cron tick skips it
    const resImmediate = await handler.registerWakeUp({
        body: JSON.stringify({ pushToken: VALID_TOKEN, activityType: 'charging' })
    });
    assert.equal(resImmediate.statusCode, 200);
    const immediateRow = fake.store.get(VALID_TOKEN);
    assert.equal(immediateRow.startAt, 0);
    assert.equal(immediateRow.lastPushTime, immediateRow.startTime);

    // With future startAt: lastPushTime stays 0 so the first tick at/after startAt sends right away
    const futureStart = Date.now() + 5 * 60 * 1000;
    const resDelayed = await handler.registerWakeUp({
        body: JSON.stringify({ pushToken: VALID_TOKEN_2, activityType: 'charging', startAt: futureStart })
    });
    assert.equal(resDelayed.statusCode, 200);
    const delayedRow = fake.store.get(VALID_TOKEN_2);
    assert.equal(delayedRow.startAt, Math.floor(futureStart));
    assert.equal(delayedRow.lastPushTime, 0);

    // Immediate cron tick should skip both rows
    const wakeRes = await handler.sendWakeUps();
    assert.equal(wakeRes.statusCode, 200);
    assert.deepEqual(sentTokens, []);

    // Once startAt is reached, the delayed row fires on the first tick
    delayedRow.startAt = Date.now() - 1000;
    fake.store.set(VALID_TOKEN_2, delayedRow);
    await handler.sendWakeUps();
    assert.deepEqual(sentTokens, [VALID_TOKEN_2]);
});

test('registerWakeUp and sendWakeUps support adaptive charging intervalMinutes with clamping and expiry', async () => {
    const fake = makeFakeDynamo();
    const sent = [];
    const fakeApn = {
        async send(notification, token) {
            sent.push({ token, expiry: notification.expiry });
            return { sent: [{ device: token }], failed: [] };
        },
        shutdown() {}
    };
    handler._test.setClients({ dynamodbClient: fake.client, apnProviderInstance: fakeApn });

    // L3 fast charger (2 min)
    const resL3 = await handler.registerWakeUp({
        body: JSON.stringify({ pushToken: VALID_TOKEN, activityType: 'charging', intervalMinutes: 2 })
    });
    assert.equal(resL3.statusCode, 200);
    assert.equal(fake.store.get(VALID_TOKEN).intervalMinutes, 2);

    // L1 slow charger (15 min)
    const resL1 = await handler.registerWakeUp({
        body: JSON.stringify({ pushToken: VALID_TOKEN_2, activityType: 'charging', intervalMinutes: 15 })
    });
    assert.equal(resL1.statusCode, 200);
    assert.equal(fake.store.get(VALID_TOKEN_2).intervalMinutes, 15);

    // Clamp below min (0 -> 2) and above max (999 -> 30), and ignore on debug (always 1)
    const token3 = 'c'.repeat(64);
    await handler.registerWakeUp({
        body: JSON.stringify({ pushToken: token3, activityType: 'charging', intervalMinutes: 0 })
    });
    assert.equal(fake.store.get(token3).intervalMinutes, 2);

    await handler.registerWakeUp({
        body: JSON.stringify({ pushToken: token3, activityType: 'charging', intervalMinutes: 999 })
    });
    assert.equal(fake.store.get(token3).intervalMinutes, 30);

    await handler.registerWakeUp({
        body: JSON.stringify({ pushToken: token3, activityType: 'debug', intervalMinutes: 15 })
    });
    assert.equal(fake.store.get(token3).intervalMinutes, 1);

    // Simulate 3 minutes elapsed: L3 (2m) and debug (1m) should fire; L1 (15m) should be skipped
    const threeMinAgo = Date.now() - 3 * 60 * 1000;
    for (const row of fake.store.values()) {
        row.lastPushTime = threeMinAgo;
        row.startTime = threeMinAgo;
    }

    const beforeSec = Math.floor(Date.now() / 1000);
    const wakeRes = await handler.sendWakeUps();
    assert.equal(wakeRes.statusCode, 200);

    const sentTokens = sent.map((s) => s.token).sort();
    assert.deepEqual(sentTokens, [VALID_TOKEN, token3].sort());

    const l3Push = sent.find((s) => s.token === VALID_TOKEN);
    assert.ok(l3Push.expiry >= beforeSec + 120 && l3Push.expiry <= beforeSec + 125);
});
