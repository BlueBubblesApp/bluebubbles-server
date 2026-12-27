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

let serverMock = null;
const { ServerInterface } = loadTypeScriptModule(
    path.join(__dirname, "../src/server/api/interfaces/serverInterface.ts"),
    {
        "@server/helpers/utils": { safeTrim: value => value.trim() },
        "@server": { Server: () => serverMock }
    }
);

test("concurrent cold-cache requests share one count query and reuse the result", async () => {
    let calls = 0;
    let release;
    const count = new Promise(resolve => (release = resolve));
    serverMock = {
        iMessageRepo: {
            getMessageCount: () => {
                calls += 1;
                return count;
            }
        }
    };

    const first = ServerInterface.getDatabaseTotals({ only: ["message"] });
    const second = ServerInterface.getDatabaseTotals({ only: ["message"] });
    assert.equal(calls, 1);

    release(42);
    assert.deepEqual(await Promise.all([first, second]), [{ messages: 42 }, { messages: 42 }]);
    assert.deepEqual(await ServerInterface.getDatabaseTotals({ only: ["message"] }), { messages: 42 });
    assert.equal(calls, 1);
});

test("a rejected count query is not cached and is retried by the next request", async () => {
    let calls = 0;
    let rejectFirst;
    const firstAttempt = new Promise((_, reject) => (rejectFirst = reject));
    serverMock = {
        iMessageRepo: {
            getHandleCount: () => {
                calls += 1;
                return calls === 1 ? firstAttempt : Promise.resolve(7);
            }
        }
    };

    const failed = Promise.allSettled([
        ServerInterface.getDatabaseTotals({ only: ["handle"] }),
        ServerInterface.getDatabaseTotals({ only: ["handle"] })
    ]);
    assert.equal(calls, 1);
    rejectFirst(new Error("database is locked"));
    assert.deepEqual(
        (await failed).map(outcome => outcome.status),
        ["rejected", "rejected"]
    );

    assert.deepEqual(await ServerInterface.getDatabaseTotals({ only: ["handle"] }), { handles: 7 });
    assert.equal(calls, 2);
});
