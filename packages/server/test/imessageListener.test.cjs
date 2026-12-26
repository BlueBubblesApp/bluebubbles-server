const assert = require("node:assert/strict");
const { EventEmitter } = require("node:events");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const test = require("node:test");
const ts = require("typescript");

const waitMs = ms => new Promise(resolve => setTimeout(resolve, ms));

// Runs the real listener & file watcher against real files
function fixture(poll = async () => []) {
    class Loggable extends EventEmitter {
        log = { debug() {}, info() {}, warn() {}, error() {} };
    }
    const load = (file, imports) => {
        const source = fs.readFileSync(path.join(__dirname, "../src/server", file), "utf8");
        const { outputText } = ts.transpileModule(source, {
            compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020, esModuleInterop: true }
        });
        const exports = {};
        new Function("exports", "require", outputText)(exports, name => imports[name] ?? require(name));
        return exports;
    };
    const { IMessageListener } = load("databases/imessage/listeners/IMessageListener.ts", {
        "@server/lib/MultiFileWatcher": load("lib/MultiFileWatcher.ts", {}),
        "@server/lib/logging/Loggable": { Loggable },
        "@server/helpers/utils": { waitMs },
        "@server": { Server: () => ({ messageManager: { prune() {} } }) },
        "../pollers": {},
        "..": {}
    });

    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bb-listener-"));
    const db = path.join(dir, "chat.db");
    const wal = path.join(dir, "chat.db-wal");
    fs.writeFileSync(db, "db");

    const polls = [];
    const listener = new IMessageListener({
        filePaths: [db, wal],
        repo: {},
        cache: { trimCaches() {} },
        pollIntervalMs: 500
    });
    listener.addPoller({
        poll: after => {
            polls.push(after);
            return poll(polls.length);
        }
    });
    const cleanup = () => {
        listener.stop();
        fs.rmSync(dir, { recursive: true, force: true });
    };
    return { listener, polls, db, wal, cleanup };
}

test("starts without a WAL, and notices when it's created, deleted & recreated", async t => {
    const { listener, polls, wal, cleanup } = fixture();
    t.after(cleanup);
    await listener.start();
    assert.equal(polls.length, 1);

    for (const content of ["first", "second one"]) {
        const before = polls.length;
        fs.writeFileSync(wal, content);
        await waitMs(1700);
        assert.ok(polls.length > before, `"${content}" was noticed`);
        fs.rmSync(wal);
        await waitMs(1700);
    }
});

test("starts when a database file disappears during the initial stat check", async t => {
    const { listener, polls, wal, cleanup } = fixture();
    t.after(cleanup);
    fs.writeFileSync(wal, "wal");

    const statSync = fs.statSync;
    let failed = false;
    fs.statSync = filePath => {
        if (filePath === wal && !failed) {
            failed = true;
            const error = new Error("ENOENT");
            error.code = "ENOENT";
            throw error;
        }
        return statSync.call(fs, filePath);
    };

    try {
        await listener.start();
        assert.equal(failed, true);
        assert.equal(polls.length, 1);
    } finally {
        fs.statSync = statSync;
    }
});

test("doesn't query the DB while nothing changes", async t => {
    const { listener, polls, cleanup } = fixture();
    t.after(cleanup);
    await listener.start();
    await waitMs(1700);
    assert.equal(polls.length, 1);
});

test("a change during a check triggers another check", async t => {
    let finishCheck;
    const { listener, polls, cleanup } = fixture(async count => {
        if (count === 2) await new Promise(resolve => (finishCheck = resolve));
        return [];
    });
    t.after(cleanup);
    await listener.start();

    listener.handleChange();
    await waitMs(700);
    assert.equal(polls.length, 2);
    listener.handleChange();
    finishCheck();
    await waitMs(700);
    assert.equal(polls.length, 3);
});

test("a stopped listener stays stopped, and doesn't affect its replacement", async t => {
    const old = fixture();
    const replacement = fixture();
    t.after(old.cleanup);
    t.after(replacement.cleanup);
    await old.listener.start();
    await replacement.listener.start();

    old.listener.handleChange();
    old.listener.stop();
    replacement.listener.handleChange();
    fs.writeFileSync(old.db, "changed");
    await waitMs(1700);
    assert.equal(old.polls.length, 1);
    assert.equal(replacement.polls.length, 2);
});
