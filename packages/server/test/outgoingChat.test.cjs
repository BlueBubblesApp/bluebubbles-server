const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const ts = require("typescript");

function fixture(rows, onEmitMatch = null) {
    const reads = [];
    const delays = [];
    const events = [];
    const removed = [];
    const server = {
        log() {},
        httpService: { sendCache: { remove: id => removed.push(id) } },
        iMessageRepo: {
            async getMessage(...args) {
                reads.push(args);
                const row = rows.shift();
                if (row instanceof Error) throw row;
                return row;
            }
        },
        emitMessageMatch: (message, tempGuid) =>
            onEmitMatch ? onEmitMatch(message, tempGuid) : events.push({ message, tempGuid })
    };
    const utils = {
        isEmpty: value => !value,
        isNotEmpty: value => !!value,
        onlyAlphaNumeric: s => s,
        waitMs: ms => delays.push(ms)
    };
    const file = path.join(__dirname, "../src/server/managers/outgoingMessageManager/messagePromise.ts");
    const source = fs.readFileSync(file, "utf8");
    const { outputText } = ts.transpileModule(source, {
        compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }
    });
    const exports = {};
    // Disable only the long send timeout. The lookup delays are recorded above.
    const load = new Function("exports", "require", "setTimeout", outputText);
    load(
        exports,
        name => (name === "@server" ? { Server: () => server } : utils),
        () => {}
    );
    const create = (message, tempGuid = "temp") => {
        const pending = new exports.MessagePromise({ chatGuid: "iMessage;-;example", sentAt: 0, tempGuid });
        return { pending, resolving: pending.resolve(message) };
    };
    const send = async (message, tempGuid = "temp") => {
        const { pending, resolving } = create(message, tempGuid);
        await resolving;
        assert.equal(await pending.promise, message);
        assert.equal(pending.isResolved, true);
    };
    return { create, send, reads, delays, events, removed };
}

const linked = () => ({ guid: "saved", chats: [{ guid: "iMessage;-;example" }] });

test("a linked message needs no retry and a send without a tempGuid needs no echo", async () => {
    const f = fixture([]);
    await f.send(linked());
    await f.send({ guid: "another", chats: [] }, null);
    assert.deepEqual(f.reads, []);
    assert.deepEqual(f.delays, []);
    assert.deepEqual(f.events, [{ message: linked(), tempGuid: "temp" }]);
});

test("a late chat join preserves the original acknowledgement and emits exactly one match", async () => {
    const saved = { ...linked(), attachments: [{ guid: "file" }] };
    const f = fixture([null, { chats: [] }, saved]);
    const message = { guid: "saved", chats: [] };
    await f.send(message);
    assert.deepEqual(f.reads, Array(3).fill(["saved", true, true]));
    assert.deepEqual(f.delays, [100, 250]);
    assert.deepEqual(f.events, [{ message: saved, tempGuid: "temp" }]);
    assert.deepEqual(message.chats, saved.chats);
});

test("the send response waits for a late chat join before resolving", async () => {
    const saved = linked();
    let release;
    const gate = new Promise(resolve => (release = resolve));
    const emitted = [];
    const f = fixture([saved], async (message, tempGuid) => {
        await gate;
        emitted.push({ message, tempGuid });
    });
    const message = { guid: "saved", chats: [] };
    const { pending, resolving } = f.create(message);
    let response = null;
    pending.promise.then(value => (response = value));

    await Promise.resolve();
    assert.equal(response, null);

    release();
    await resolving;
    assert.deepEqual(message.chats, saved.chats);
    assert.equal(await pending.promise, message);
    assert.equal(response, message);
    assert.deepEqual(emitted, [{ message: saved, tempGuid: "temp" }]);
});

test("missing or invalid chat data never turns a completed send into a failed send", async () => {
    const f = fixture([new Error("lookup failed"), { chats: [{ guid: " " }] }, null]);
    await f.send({ guid: "saved", chats: [] });
    assert.equal(f.reads.length, 3);
    assert.deepEqual(f.removed, ["temp"]);
    assert.deepEqual(f.events, []);
});

test("the send response doesn't wait for clients to be notified", async () => {
    let delivered;
    const f = fixture([], () => new Promise(resolve => (delivered = resolve)));
    const message = linked();
    const { pending, resolving } = f.create(message);
    let response = null;
    pending.promise.then(value => (response = value));

    // A push can take as long as Firebase needs, e.g. until it times out during an outage
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(response, message);

    delivered();
    await resolving;
});
