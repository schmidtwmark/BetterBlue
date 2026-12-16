const AWS = require('aws-sdk');
const apn = require('@parse/node-apn');

let dynamodb = new AWS.DynamoDB.DocumentClient();
let ssm = new AWS.SSM();

const TABLE_NAME = process.env.TABLE_NAME || 'betterblue-wakeup-schedules-dev';

// APNs configuration from environment (APNS_KEY can also be loaded lazily from
// SSM Parameter Store via APNS_KEY_SSM_PARAM so the private key isn't baked
// into CloudFormation templates or unrelated Lambda functions' env vars).
const APNS_KEY_ID = process.env.APNS_KEY_ID;
const APNS_TEAM_ID = process.env.APNS_TEAM_ID;
const APNS_KEY_ENV = process.env.APNS_KEY;
const APNS_KEY_SSM_PARAM = process.env.APNS_KEY_SSM_PARAM;
const APNS_BUNDLE_ID = process.env.APNS_BUNDLE_ID || 'com.markschmidt.BetterBlue';
const APNS_ENVIRONMENT = process.env.APNS_ENVIRONMENT || 'development';

let cachedApnsKey = APNS_KEY_ENV || null;
let apnProvider = null;

async function resolveAPNsKey() {
    if (cachedApnsKey) return cachedApnsKey;
    if (!APNS_KEY_SSM_PARAM) return null;
    const res = await ssm.getParameter({
        Name: APNS_KEY_SSM_PARAM,
        WithDecryption: true
    }).promise();
    cachedApnsKey = res?.Parameter?.Value || null;
    return cachedApnsKey;
}

// Initialize APNs provider (reused across Lambda invocations)
async function getAPNsProvider() {
    if (!apnProvider) {
        const key = await resolveAPNsKey();
        if (!key || !APNS_KEY_ID || !APNS_TEAM_ID) {
            console.warn('⚠️ APNs credentials not configured');
            return null;
        }

        apnProvider = new apn.Provider({
            token: {
                key,
                keyId: APNS_KEY_ID,
                teamId: APNS_TEAM_ID
            },
            production: APNS_ENVIRONMENT === 'production'
        });

        console.log(`✅ APNs provider initialized (${APNS_ENVIRONMENT} mode)`);
    }
    return apnProvider;
}

function resetAPNsProvider() {
    if (apnProvider) {
        try { apnProvider.shutdown(); } catch { /* ignore */ }
        apnProvider = null;
    }
}

/**
 * Send a notification via APNs, recreating the provider once if Lambda thaw
 * hit a stale frozen HTTP/2 transport error (failure.error with no HTTP status).
 */
async function sendAPNsWithRetry(provider, notification, token) {
    let result = await provider.send(notification, token);
    const firstFailure = result.failed?.[0];
    if (firstFailure && !firstFailure.status && firstFailure.error) {
        console.warn('⚠️ APNs transport error on warm session, resetting provider and retrying once:', firstFailure.error.message || firstFailure.error);
        resetAPNsProvider();
        const freshProvider = await getAPNsProvider();
        if (freshProvider) {
            result = await freshProvider.send(notification, token);
        }
    }
    return result;
}

const INVALID_TOKEN_REASONS = new Set([
    'Unregistered',
    'BadDeviceToken',
    'ExpiredToken',
    'DeviceTokenNotForTopic'
]);

function isInvalidTokenFailure(failure) {
    if (!failure) return false;
    return Number(failure.status) === 410 || INVALID_TOKEN_REASONS.has(failure.response?.reason);
}

function describeAPNsFailure(failure) {
    if (!failure) return 'unknown';
    const status = failure.status ?? 'transport';
    const reason = failure.response?.reason || failure.error?.message || 'unknown';
    return `${status} - ${reason}`;
}

// Default wakeup intervals in minutes by activity type. Clients can also pass
// an explicit `intervalMinutes` for `charging` (clamped to [MIN, MAX]) so L3
// DC fast charges poll every 2 min while multi-hour L1/L2 charges poll every
// 10-15 min to stay within iOS's silent background push budget.
const WAKEUP_INTERVALS = {
    debug: 1,       // 1 minute for debug
    charging: 10,   // default for legacy clients (L2 AC)
};
const MIN_CHARGING_INTERVAL_MINUTES = 2;
const MAX_CHARGING_INTERVAL_MINUTES = 30;
const SUPPORTED_ACTIVITY_TYPES = new Set(Object.keys(WAKEUP_INTERVALS));

function resolveIntervalMinutes(activityType, requestedInterval) {
    const defaultInterval = Object.hasOwn(WAKEUP_INTERVALS, activityType)
        ? WAKEUP_INTERVALS[activityType]
        : WAKEUP_INTERVALS.charging;
    if (activityType !== 'charging' || !Number.isFinite(requestedInterval)) {
        return defaultInterval;
    }
    const rounded = Math.round(requestedInterval);
    return Math.min(MAX_CHARGING_INTERVAL_MINUTES, Math.max(MIN_CHARGING_INTERVAL_MINUTES, rounded));
}

// Registrations expire this long after their wakeups begin.
const REGISTRATION_LIFETIME_MINUTES = 480;
// A delayed start (a car waiting on its charging schedule) can be at
// most this far out.
const MAX_START_DELAY_MS = 24 * 60 * 60 * 1000;
// EventBridge 1-min cron jitter tolerance (minutes) so a tick firing a few
// seconds early doesn't slip a 5-min wakeup to 6 min (or 1-min debug to 2 min).
const INTERVAL_JITTER_MINUTES = 0.5;
// Cap concurrent APNs/DynamoDB operations during cron fanout.
const MAX_SEND_CONCURRENCY = 25;

// Nightly charge check rows share the table, keyed apart from wakeup
// rows so one device can have both.
const NIGHTLY_PREFIX = 'nightly#';
// Attempts per night: at the set time, then every 10 minutes until the
// app answers (a car still waiting on its schedule gets another look).
const NIGHTLY_ATTEMPTS = 3;
const NIGHTLY_ATTEMPT_SPACING_MINUTES = 10;

const PUSH_TOKEN_PATTERN = /^[0-9a-f]{32,400}$/i;

function isValidPushToken(token) {
    return typeof token === 'string' && PUSH_TOKEN_PATTERN.test(token);
}

function isPlainObject(value) {
    return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function sanitizeForLog(value, maxLength = 64) {
    return String(value ?? '').replace(/[\r\n\t\x00-\x1f\x7f]/g, ' ').slice(0, maxLength);
}

function respond(statusCode, body) {
    return {
        statusCode,
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(body)
    };
}

function parseJSONBody(event) {
    if (event?.body === undefined || event?.body === null || event?.body === '') {
        return { ok: true, value: {} };
    }
    try {
        const parsed = typeof event.body === 'string' ? JSON.parse(event.body) : event.body;
        if (!isPlainObject(parsed)) {
            return { ok: false, error: 'Request body must be a JSON object' };
        }
        return { ok: true, value: parsed };
    } catch {
        return { ok: false, error: 'Invalid JSON body' };
    }
}

async function runWithConcurrency(items, limit, worker) {
    let nextIndex = 0;
    const workerCount = Math.min(limit, items.length);
    const workers = Array.from({ length: workerCount }, async () => {
        while (nextIndex < items.length) {
            const current = nextIndex++;
            await worker(items[current]);
        }
    });
    await Promise.all(workers);
}

async function scanAllItems() {
    const items = [];
    let lastKey;
    do {
        const params = { TableName: TABLE_NAME };
        if (lastKey) params.ExclusiveStartKey = lastKey;
        const page = await dynamodb.scan(params).promise();
        if (Array.isArray(page.Items)) {
            items.push(...page.Items);
        }
        lastKey = page.LastEvaluatedKey;
    } while (lastKey);
    return items;
}

// MARK: - Nightly timing (pure, exported for tests)

/** The wall clock in `timeZone` at `now`: { date: 'YYYY-MM-DD', minutes }. */
function localClock(now, timeZone) {
    const parts = Object.fromEntries(
        new Intl.DateTimeFormat('en-CA', {
            timeZone,
            year: 'numeric', month: '2-digit', day: '2-digit',
            hour: '2-digit', minute: '2-digit', hourCycle: 'h23'
        }).formatToParts(new Date(now)).map((p) => [p.type, p.value])
    );
    return {
        date: `${parts.year}-${parts.month}-${parts.day}`,
        minutes: Number(parts.hour) * 60 + Number(parts.minute)
    };
}

function previousDate(dateString) {
    const date = new Date(`${dateString}T12:00:00Z`);
    date.setUTCDate(date.getUTCDate() - 1);
    return date.toISOString().slice(0, 10);
}

function parseClockTime(time) {
    if (typeof time !== 'string') return null;
    const match = /^([01]\d|2[0-3]):([0-5]\d)$/.exec(time);
    return match ? Number(match[1]) * 60 + Number(match[2]) : null;
}

function isValidTimeZone(timeZone) {
    try {
        new Intl.DateTimeFormat('en-US', { timeZone });
        return typeof timeZone === 'string' && timeZone.length > 0;
    } catch {
        return false;
    }
}

/**
 * The night a check belongs to: the local date its set time last came
 * round on. A 23:35 check answered at 00:10 still belongs to the
 * previous date.
 */
function nightKey(row, now) {
    const target = parseClockTime(row.time);
    const { date, minutes } = localClock(now, row.timeZone);
    return minutes >= target ? date : previousDate(date);
}

/**
 * Whether a nightly row is due a push now, and which attempt it is:
 * { night, attempt } or null. Attempts run at the set time and every
 * NIGHTLY_ATTEMPT_SPACING_MINUTES after, until the app acknowledges the
 * night or NIGHTLY_ATTEMPTS are used up.
 */
function nightlyAttemptDue(row, now) {
    const target = parseClockTime(row.time);
    if (target === null || !isValidTimeZone(row.timeZone)) return null;
    const { minutes } = localClock(now, row.timeZone);
    const night = nightKey(row, now);
    if (row.ackedNight === night) return null;
    const sinceTarget = (minutes - target + 1440) % 1440;
    const attempt = Math.floor(sinceTarget / NIGHTLY_ATTEMPT_SPACING_MINUTES);
    if (attempt >= NIGHTLY_ATTEMPTS) return null;
    const lastAttempt = row.lastNight === night ? (row.lastAttempt ?? -1) : -1;
    if (attempt <= lastAttempt) return null;
    return { night, attempt };
}

exports._test = {
    localClock,
    previousDate,
    parseClockTime,
    isValidTimeZone,
    isValidPushToken,
    isPlainObject,
    isInvalidTokenFailure,
    nightKey,
    nightlyAttemptDue,
    setClients({ dynamodbClient, apnProviderInstance, ssmClient } = {}) {
        if (dynamodbClient !== undefined) dynamodb = dynamodbClient;
        if (apnProviderInstance !== undefined) apnProvider = apnProviderInstance;
        if (ssmClient !== undefined) ssm = ssmClient;
    }
};

// API Handler: Register device for wakeup pushes
exports.registerWakeUp = async (event) => {
    try {
        const parsed = parseJSONBody(event);
        if (!parsed.ok) return respond(400, { error: parsed.error });
        const { pushToken, activityType, startAt, intervalMinutes } = parsed.value;

        if (!isValidPushToken(pushToken)) {
            return respond(400, { error: 'Invalid or missing pushToken' });
        }

        // Default to 'charging' for legacy clients that don't send the
        // type. Reject anything else not in our supported set so that
        // stale / experimental types (e.g. 'climate') can't take up
        // backend slots.
        const resolvedType = activityType || 'charging';
        if (typeof resolvedType !== 'string' || !SUPPORTED_ACTIVITY_TYPES.has(resolvedType)) {
            console.warn(`⚠️ Rejected register: unsupported activityType "${sanitizeForLog(resolvedType)}"`);
            return respond(400, {
                error: 'Unsupported activityType',
                supported: Array.from(SUPPORTED_ACTIVITY_TYPES)
            });
        }

        // A car waiting on its charging schedule needs no wakeups until
        // the charge is due; `startAt` (ms) holds them until then.
        const now = Date.now();
        const delayedStart = Number.isFinite(startAt) && startAt > now && startAt - now <= MAX_START_DELAY_MS
            ? Math.floor(startAt)
            : 0;

        const resolvedInterval = resolveIntervalMinutes(resolvedType, intervalMinutes);

        // Store the push token with activity type for interval-based wakeups.
        // When no future startAt is supplied, seed lastPushTime to `now` so
        // freshly-registered charging activities wait one full interval before
        // their first wakeup instead of firing on the next 1-minute cron tick
        // while automaker cached endpoints may still lag behind start-charge.
        await dynamodb.put({
            TableName: TABLE_NAME,
            Item: {
                pushToken,
                activityType: resolvedType,
                intervalMinutes: resolvedInterval,
                startTime: now,
                startAt: delayedStart,
                lastPushTime: delayedStart ? 0 : now,
                wakeupCount: 0,
                status: 'active'
            }
        }).promise();

        const delay = delayedStart ? `, starting in ${Math.round((delayedStart - now) / 60000)}min` : '';
        console.log(`✅ Registered device for wakeup pushes: ${pushToken.substring(0, 12)}... (type: ${resolvedType}, interval: ${resolvedInterval}min${delay})`);

        return respond(200, { success: true });
    } catch (error) {
        console.error('❌ Error in registerWakeUp:', error);
        return respond(500, { error: 'Internal server error' });
    }
};

// API Handler: Unregister wakeup
exports.unregisterWakeUp = async (event) => {
    try {
        const parsed = parseJSONBody(event);
        if (!parsed.ok) return respond(400, { error: parsed.error });
        const { pushToken } = parsed.value;

        if (!isValidPushToken(pushToken)) {
            return respond(400, { error: 'Invalid or missing pushToken' });
        }

        await dynamodb.delete({
            TableName: TABLE_NAME,
            Key: { pushToken }
        }).promise();

        console.log(`✅ Unregistered device: ${pushToken.substring(0, 12)}...`);

        return respond(200, { success: true });
    } catch (error) {
        console.error('❌ Error in unregisterWakeUp:', error);
        return respond(500, { error: 'Internal server error' });
    }
};

// Scheduled Handler: Send background wakeup pushes (runs every minute)
exports.sendWakeUps = async () => {
    try {
        const provider = await getAPNsProvider();
        if (!provider) {
            console.error('❌ APNs not configured');
            return { statusCode: 500, body: 'APNs not configured' };
        }

        const now = Date.now();

        // Wakeup registrations and nightly checks share the table.
        const allItems = await scanAllItems();
        const activeRows = allItems.filter((item) => item.status === 'active' && item.kind !== 'nightly');
        const nightlyRows = allItems.filter((item) => item.kind === 'nightly');

        let sentCount = 0;
        let skippedCount = 0;
        let removedCount = 0;

        await runWithConcurrency(activeRows, MAX_SEND_CONCURRENCY, async (registration) => {
            const tokenShort = sanitizeForLog(registration.pushToken, 8);
            try {
                if (!isValidPushToken(registration.pushToken)) {
                    console.warn(`⚠️ Skipping malformed wakeup token ${tokenShort}`);
                    skippedCount++;
                    return;
                }

                const activityType = registration.activityType || 'charging';
                const intervalMinutes = resolveIntervalMinutes(activityType, registration.intervalMinutes);

                // Wakeups begin at `startAt` when the app delayed them
                // (a car waiting on its schedule), else at registration.
                const startTime = Number.isFinite(registration.startTime) ? registration.startTime : 0;
                const startAt = Number.isFinite(registration.startAt) ? registration.startAt : 0;
                const activeSince = Math.max(startTime, startAt);
                if (now < activeSince) {
                    skippedCount++;
                    return;
                }
                const minutesSinceStart = (now - activeSince) / (1000 * 60);
                const minutesSinceLastPush = (now - (registration.lastPushTime || 0)) / (1000 * 60);

                // Auto-expire after 8 hours of wakeups
                if (minutesSinceStart > REGISTRATION_LIFETIME_MINUTES) {
                    await dynamodb.delete({
                        TableName: TABLE_NAME,
                        Key: { pushToken: registration.pushToken }
                    }).promise();
                    removedCount++;
                    return;
                }

                // Allow slight EventBridge cron jitter so 5-min/1-min intervals don't slip a full minute.
                if (registration.lastPushTime && minutesSinceLastPush < intervalMinutes - INTERVAL_JITTER_MINUTES) {
                    skippedCount++;
                    return;
                }

                const notification = new apn.Notification();
                notification.topic = APNS_BUNDLE_ID;
                notification.pushType = 'background';
                notification.priority = 5; // Must be 5 for background pushes
                notification.expiry = Math.floor(now / 1000) + Math.max(60, intervalMinutes * 60);
                notification.contentAvailable = true;
                notification.payload = {
                    liveActivityWakeup: true
                };

                const apnsResult = await sendAPNsWithRetry(provider, notification, registration.pushToken);

                if (apnsResult.sent.length > 0) {
                    const newCount = (registration.wakeupCount || 0) + 1;
                    try {
                        await dynamodb.update({
                            TableName: TABLE_NAME,
                            Key: { pushToken: registration.pushToken },
                            ConditionExpression: 'attribute_exists(pushToken) AND #s = :active AND startTime = :startTime',
                            ExpressionAttributeNames: { '#s': 'status' },
                            UpdateExpression: 'SET lastPushTime = :now, wakeupCount = :count',
                            ExpressionAttributeValues: {
                                ':active': 'active',
                                ':startTime': startTime,
                                ':now': now,
                                ':count': newCount
                            }
                        }).promise();
                    } catch (updateErr) {
                        if (updateErr.code !== 'ConditionalCheckFailedException') {
                            throw updateErr;
                        }
                    }
                    sentCount++;
                }

                if (apnsResult.failed.length > 0) {
                    const failure = apnsResult.failed[0];
                    console.error(`❌ APNs error for ${tokenShort}: ${describeAPNsFailure(failure)}`);

                    if (isInvalidTokenFailure(failure)) {
                        await dynamodb.delete({
                            TableName: TABLE_NAME,
                            Key: { pushToken: registration.pushToken }
                        }).promise();
                        console.log(`🗑️ Removed invalid token ${tokenShort}`);
                    }
                }
            } catch (error) {
                console.error(`❌ Error processing ${tokenShort}:`, error);
            }
        });

        const nightlySent = await sendNightlyChecks(provider, nightlyRows, now);

        console.log(`📋 ${activeRows.length} active · sent ${sentCount} · skipped ${skippedCount} · expired ${removedCount} · nightly ${nightlySent}/${nightlyRows.length}`);

        return { statusCode: 200, body: `Sent wakeups to ${sentCount}/${activeRows.length} devices` };
    } catch (error) {
        console.error('❌ Error in sendWakeUps:', error);
        return { statusCode: 500, body: 'Internal server error' };
    }
};

// MARK: - Nightly charge check

/** Sends the nightly checks that are due. Returns how many went out. */
async function sendNightlyChecks(provider, rows, now) {
    let sent = 0;
    await runWithConcurrency(rows, MAX_SEND_CONCURRENCY, async (row) => {
        let tokenShort = 'unknown';
        try {
            const due = nightlyAttemptDue(row, now);
            if (!due) return;
            tokenShort = sanitizeForLog(row.deviceToken, 8);
            if (!isValidPushToken(row.deviceToken)) {
                console.warn(`⚠️ Skipping malformed nightly token ${tokenShort}`);
                return;
            }

            const notification = new apn.Notification();
            notification.topic = APNS_BUNDLE_ID;
            notification.pushType = 'background';
            notification.priority = 5; // Must be 5 for background pushes
            notification.expiry = Math.floor(now / 1000) + 5 * 60;
            notification.contentAvailable = true;
            notification.payload = { nightlyChargeCheck: true };

            const apnsResult = await sendAPNsWithRetry(provider, notification, row.deviceToken);
            if (apnsResult.sent.length > 0) {
                sent++;
                try {
                    await dynamodb.update({
                        TableName: TABLE_NAME,
                        Key: { pushToken: row.pushToken },
                        ConditionExpression: 'attribute_exists(pushToken) AND kind = :nightly',
                        UpdateExpression: 'SET lastNight = :night, lastAttempt = :attempt',
                        ExpressionAttributeValues: {
                            ':nightly': 'nightly',
                            ':night': due.night,
                            ':attempt': due.attempt
                        }
                    }).promise();
                } catch (updateErr) {
                    if (updateErr.code !== 'ConditionalCheckFailedException') {
                        throw updateErr;
                    }
                }
                console.log(`🌙 ${tokenShort}: nightly check ${due.night} attempt ${due.attempt + 1}`);
            }
            if (apnsResult.failed.length > 0) {
                const failure = apnsResult.failed[0];
                console.error(`❌ Nightly APNs error for ${tokenShort}: ${describeAPNsFailure(failure)}`);
                if (isInvalidTokenFailure(failure)) {
                    await dynamodb.delete({ TableName: TABLE_NAME, Key: { pushToken: row.pushToken } }).promise();
                    console.log(`🗑️ Removed nightly check for invalid token ${tokenShort}`);
                }
            }
        } catch (error) {
            console.error(`❌ Error sending nightly check to ${tokenShort}:`, error);
        }
    });
    return sent;
}

// API Handler: Register (or re-time) a device's nightly charge check.
// Stores only the device token, a local time, and its time zone.
exports.registerNightly = async (event) => {
    try {
        const parsed = parseJSONBody(event);
        if (!parsed.ok) return respond(400, { error: parsed.error });
        const { pushToken, time, timeZone } = parsed.value;
        if (!isValidPushToken(pushToken) || parseClockTime(time) === null || !isValidTimeZone(timeZone)) {
            return respond(400, { error: 'Expected valid pushToken, time (HH:mm), and timeZone' });
        }
        // Use update so re-syncing during the check window preserves
        // ackedNight / lastNight / lastAttempt instead of re-firing pushes.
        await dynamodb.update({
            TableName: TABLE_NAME,
            Key: { pushToken: NIGHTLY_PREFIX + pushToken },
            UpdateExpression: 'SET kind = :kind, #s = :status, deviceToken = :deviceToken, #t = :time, timeZone = :timeZone, createdAt = if_not_exists(createdAt, :now)',
            ExpressionAttributeNames: { '#s': 'status', '#t': 'time' },
            ExpressionAttributeValues: {
                ':kind': 'nightly',
                ':status': 'nightly',
                ':deviceToken': pushToken,
                ':time': time,
                ':timeZone': timeZone,
                ':now': Date.now()
            }
        }).promise();
        console.log(`🌙 Nightly check for ${pushToken.substring(0, 8)} at ${time} ${sanitizeForLog(timeZone)}`);
        return respond(200, { success: true });
    } catch (error) {
        console.error('❌ Error in registerNightly:', error);
        return respond(500, { error: 'Internal server error' });
    }
};

exports.unregisterNightly = async (event) => {
    try {
        const parsed = parseJSONBody(event);
        if (!parsed.ok) return respond(400, { error: parsed.error });
        const { pushToken } = parsed.value;
        if (!isValidPushToken(pushToken)) {
            return respond(400, { error: 'Invalid or missing pushToken' });
        }
        await dynamodb.delete({ TableName: TABLE_NAME, Key: { pushToken: NIGHTLY_PREFIX + pushToken } }).promise();
        console.log(`🌙 Nightly check removed for ${pushToken.substring(0, 8)}`);
        return respond(200, { success: true });
    } catch (error) {
        console.error('❌ Error in unregisterNightly:', error);
        return respond(500, { error: 'Internal server error' });
    }
};

// API Handler: The app looked and has an answer for tonight (charging,
// not charging), so no more attempts until tomorrow.
exports.ackNightly = async (event) => {
    try {
        const parsed = parseJSONBody(event);
        if (!parsed.ok) return respond(400, { error: parsed.error });
        const { pushToken, outcome } = parsed.value;
        if (!isValidPushToken(pushToken)) {
            return respond(400, { error: 'Invalid or missing pushToken' });
        }
        const key = { pushToken: NIGHTLY_PREFIX + pushToken };
        const { Item: row } = await dynamodb.get({ TableName: TABLE_NAME, Key: key }).promise();
        if (!row || parseClockTime(row.time) === null || !isValidTimeZone(row.timeZone)) {
            return respond(404, { error: 'No nightly check registered' });
        }
        const night = nightKey(row, Date.now());
        const safeOutcome = sanitizeForLog(outcome || 'unknown', 32);
        try {
            await dynamodb.update({
                TableName: TABLE_NAME,
                Key: key,
                ConditionExpression: 'attribute_exists(pushToken) AND kind = :nightly',
                UpdateExpression: 'SET ackedNight = :night, lastOutcome = :outcome',
                ExpressionAttributeValues: {
                    ':nightly': 'nightly',
                    ':night': night,
                    ':outcome': safeOutcome
                }
            }).promise();
        } catch (updateErr) {
            if (updateErr.code === 'ConditionalCheckFailedException') {
                return respond(404, { error: 'No nightly check registered' });
            }
            throw updateErr;
        }
        console.log(`🌙 ${pushToken.substring(0, 8)} answered ${night}: ${safeOutcome}`);
        return respond(200, { success: true });
    } catch (error) {
        console.error('❌ Error in ackNightly:', error);
        return respond(500, { error: 'Internal server error' });
    }
};

// MARK: - Push-to-start relay

// APNs caps Live Activity payloads at 4 KB.
const MAX_LIVE_ACTIVITY_PAYLOAD_BYTES = 4096;

// API Handler: Start a Live Activity on the phone with a push — the only
// way a backgrounded app can get one started. The app sends the
// attributes and content state; it sends stand-ins that identify
// nothing, and fills the card in once it appears. Nothing is stored.
exports.startLiveActivity = async (event) => {
    try {
        const parsed = parseJSONBody(event);
        if (!parsed.ok) return respond(400, { error: parsed.error });
        const { pushToStartToken, attributes, contentState, alert, staleDate } = parsed.value;
        if (!isValidPushToken(pushToStartToken) || !isPlainObject(attributes) || !isPlainObject(contentState)) {
            return respond(400, { error: 'Expected pushToStartToken, attributes, and contentState' });
        }
        const provider = await getAPNsProvider();
        if (!provider) return respond(500, { error: 'APNs not configured' });

        const now = Math.floor(Date.now() / 1000);
        const aps = {
            timestamp: now,
            event: 'start',
            'attributes-type': 'VehicleActivityAttributes',
            attributes,
            'content-state': contentState,
            alert: {
                title: String(alert?.title || 'Charging Started').slice(0, 64),
                body: String(alert?.body || '').slice(0, 128)
            }
        };
        if (Number.isFinite(staleDate) && staleDate > now) aps['stale-date'] = Math.floor(staleDate);

        const notification = new apn.Notification();
        notification.topic = `${APNS_BUNDLE_ID}.push-type.liveactivity`;
        notification.pushType = 'liveactivity';
        notification.priority = 10;
        notification.expiry = now + 5 * 60;
        notification.rawPayload = { aps };
        if (notification.length() > MAX_LIVE_ACTIVITY_PAYLOAD_BYTES) {
            return respond(413, { error: 'Payload too large' });
        }

        const result = await sendAPNsWithRetry(provider, notification, pushToStartToken);
        if (result.sent.length > 0) {
            console.log(`🚀 Push-to-start sent to ${pushToStartToken.substring(0, 8)}`);
            return respond(200, { success: true });
        }
        const failure = result.failed[0];
        console.error(`❌ Push-to-start failed for ${pushToStartToken.substring(0, 8)}: ${describeAPNsFailure(failure)}`);
        return respond(502, { error: failure?.response?.reason || 'APNs rejected the push' });
    } catch (error) {
        console.error('❌ Error in startLiveActivity:', error);
        return respond(500, { error: 'Internal server error' });
    }
};
