const assert = require("node:assert/strict");
const path = require("node:path");
const test = require("node:test");
const babel = require("@babel/core");

const loadTypeScriptModule = (modulePath, overrides = {}) => {
    const transformed = babel.transformFileSync(modulePath, {
        presets: [
            [require.resolve("@babel/preset-env"), { targets: { node: "20" }, modules: "commonjs" }],
            require.resolve("@babel/preset-typescript")
        ]
    });
    const loadedModule = { exports: {} };
    const loadModule = new Function("module", "exports", "require", transformed.code);
    const customRequire = request => overrides[request] ?? require(request);
    loadModule(loadedModule, loadedModule.exports, customRequire);
    return loadedModule.exports;
};

const constants = loadTypeScriptModule(
    path.join(__dirname, "../src/server/databases/imessage/pollers/constants.ts")
);
const { EventCache, KeyedEventCache } = loadTypeScriptModule(
    path.join(__dirname, "../src/server/eventCache/index.ts"),
    {
        "@server/helpers/utils": {
            isEmpty: value => value === null || value === undefined || value.length === 0
        }
    }
);
const pollers = loadTypeScriptModule(
    path.join(__dirname, "../src/server/databases/imessage/pollers/index.ts"),
    {
        "@server/eventCache": { EventCache, KeyedEventCache },
        "@server/events": { CHAT_READ_STATUS_CHANGED: "chat-read-status-changed" },
        "@server/lib/logging/Loggable": { Loggable: class {} },
        "./constants": constants
    }
);
let serverMock = { messageManager: { resolve() {} } };
const { MessagePoller } = loadTypeScriptModule(
    path.join(__dirname, "../src/server/databases/imessage/pollers/MessagePoller.ts"),
    {
        ".": pollers,
        "../entity/Message": {},
        "@server/helpers/utils": { isEmpty: value => value === null || value === undefined || value.length === 0 },
        "@server": { Server: () => serverMock },
        "./constants": constants
    }
);

const now = Date.now();
const makeMessage = (rowId, overrides = {}) => ({
    ROWID: rowId,
    guid: `guid-${rowId}`,
    text: `message ${rowId}`,
    dateCreated: new Date(now - 1000 * 60 * 60 * 2),
    isFromMe: false,
    isDelivered: true,
    dateDelivered: null,
    dateRead: null,
    dateEdited: null,
    dateRetracted: null,
    hasUnsentParts: false,
    didNotifyRecipient: false,
    itemType: 0,
    groupActionType: 0,
    isSent: true,
    chats: [{ guid: "iMessage;-;example", isGroup: false }],
    attachments: [],
    ...overrides
});

const rowIdsFromHydration = query => {
    const statement = query.where?.[0]?.statement ?? "";
    return new Set([...statement.matchAll(/\d+/g)].map(match => Number(match[0])));
};

test("drains a late-delivery backlog larger than one page in a single poll", async () => {
    const messages = Array.from({ length: 150 }, (_, index) => makeMessage(index + 11));
    const calls = [];
    const repo = {
        async getMessages(query) {
            calls.push(query);
            if (query.orderBy === "message.dateCreated") return [[], 0];
            if (query.orderBy === "message.ROWID") {
                const lastRowId = query.where[0].args.lastRowId;
                const page = messages.filter(message => message.ROWID > lastRowId).slice(0, query.limit);
                return [page, page.length];
            }
            if (query.withAttachments) {
                const ids = rowIdsFromHydration(query);
                return [messages.filter(message => ids.has(message.ROWID)), ids.size];
            }
            return [[], 0];
        }
    };

    const poller = new MessagePoller(repo, new pollers.IMessageCache());
    poller.lastRowId = 10;
    poller.seedRowId = 10;
    poller.lastReconcileAt = now;

    const results = await poller.poll(new Date(now - 1000 * 60 * 60));

    assert.equal(results.length, 150);
    assert.equal(poller.lastRowId, 160);
    const pages = calls.filter(query => query.orderBy === "message.ROWID");
    assert.deepEqual(pages.map(query => query.where[0].args.lastRowId), [10, 110]);
    assert.deepEqual(pages.map(query => query.limit), [100, 100]);
});

test("the initial seed poll does not hydrate attachments", async () => {
    const seed = makeMessage(5);
    const calls = [];
    const repo = {
        async getMessages(query) {
            calls.push(query);
            return [[seed], 1];
        },
        async getLastMessageRowId() {
            return seed.ROWID;
        }
    };

    const poller = new MessagePoller(repo, new pollers.IMessageCache());
    const results = await poller.poll(new Date(now - 1000 * 60 * 10));

    assert.deepEqual(results, []);
    assert.equal(poller.lastRowId, 5);
    assert.equal(calls.some(query => query.withAttachments), false);
});

test("a from-me message without a chat does not throw while filtering", async () => {
    const message = makeMessage(20, {
        isFromMe: true,
        isDelivered: false,
        dateRead: new Date(now - 1000 * 60 * 5),
        chats: []
    });
    const repo = {
        async getMessages(query) {
            if (query.orderBy === "message.dateCreated") return [[message], 1];
            if (query.orderBy === "message.ROWID") return [[], 0];
            if (query.withAttachments) return [[message], 1];
            return [[], 0];
        }
    };

    const poller = new MessagePoller(repo, new pollers.IMessageCache());
    poller.lastRowId = 20;
    poller.lastReconcileAt = now;

    const results = await poller.poll(new Date(now - 1000 * 60 * 10));

    assert.equal(results.length, 1);
    assert.equal(results[0].data, message);
});

// Mimics the inner join on chats: a message is invisible until its chat join has been written
const makeRepo = (messages, onHydrate = () => {}) => ({
    async getMessages(query) {
        const visible = messages.filter(message => message.chats.length > 0);
        if (query.orderBy === "message.dateCreated") return [[], 0];
        if (query.orderBy === "message.ROWID") {
            const page = visible.filter(m => m.ROWID > query.where[0].args.lastRowId).slice(0, query.limit);
            return [page, page.length];
        }
        onHydrate();
        const ids = rowIdsFromHydration(query);
        return [visible.filter(message => ids.has(message.ROWID)), ids.size];
    },
    async getLastMessageRowId() {
        return 10;
    }
});

test("a late message is emitted once its chat join is written, even if a newer one was handled first", async () => {
    const late = makeMessage(11, { chats: [] });
    const messages = [makeMessage(10), late, makeMessage(12)];
    const poller = new MessagePoller(makeRepo(messages), new pollers.IMessageCache());
    const poll = async () => (await poller.poll(new Date(now))).map(result => result.data.ROWID);

    assert.deepEqual(await poll(), []);
    assert.deepEqual(await poll(), [12]);
    late.chats = [{ guid: "iMessage;-;example", isGroup: false }];
    assert.deepEqual(await poll(), [11]);
    assert.deepEqual(await poll(), []);
});

test("late messages aren't lost when loading their attachments fails", async () => {
    const messages = Array.from({ length: 150 }, (_, index) => makeMessage(index + 11));
    let shouldFail = true;
    const repo = makeRepo(messages, () => {
        if (shouldFail) throw new Error("SQLITE_BUSY: database is locked");
    });
    const poller = new MessagePoller(repo, new pollers.IMessageCache());
    await poller.poll(new Date(now));

    await assert.rejects(poller.poll(new Date(now)), /SQLITE_BUSY/);
    shouldFail = false;
    assert.equal((await poller.poll(new Date(now))).length, 150);
});
