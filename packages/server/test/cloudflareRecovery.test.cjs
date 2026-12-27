const assert = require("node:assert/strict");
const { EventEmitter } = require("node:events");
const { existsSync, readFileSync } = require("node:fs");
const { join } = require("node:path");
const test = require("node:test");
const ts = require("typescript");

const first = "https://first.trycloudflare.com";
const second = "https://second.trycloudflare.com";

// Exercise the real spawner, manager and service without starting a daemon or making network requests.
function fixture({ isMinMonterey = true, arch = "x64" } = {}) {
    const children = [];
    const timers = new Map();
    const config = { proxy_service: "Cloudflare", socket_port: 1234 };
    const repo = { getConfig: key => config[key], setConfig: (key, value) => (config[key] = value) };
    const server = { repo, relaunches: 0, relaunch: () => (server.relaunches += 1) };
    const axios = { head: async () => ({ status: 200 }) };
    const spawn = command => {
        const child = Object.assign(new EventEmitter(), {
            command,
            stdout: new EventEmitter(), stderr: new EventEmitter(),
            kill: () => child.emit("exit", null, "SIGTERM"),
            announce: url => child.stderr.emit("data", `INF | ${url} |`)
        });
        children.push(child);
        return child;
    };
    class Loggable extends EventEmitter {
        log = { debug() {}, info() {}, warn() {}, error() {} };
    }
    const imports = {
        path: require("node:path"), axios, child_process: { spawn },
        "@server": { Server: () => server },
        "@server/env": { isMinMonterey },
        "@server/fileSystem": { FileSystem: { resources: "/unused" } },
        "@server/helpers/utils": {
            isEmpty: x => !x, isNotEmpty: Boolean, onlyAlphaNumeric: x => x, waitMs: async () => {}
        },
        "@server/lib/logging/Loggable": { Loggable }, "./logging/Loggable": { Loggable }
    };
    function load(file) {
        const source = readFileSync(join(__dirname, "../src/server", file + ".ts"), "utf8");
        const { outputText } = ts.transpileModule(source, {
            compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020, esModuleInterop: true }
        });
        const exports = {};
        new Function("exports", "require", "setTimeout", "clearTimeout", "process", outputText)(
            exports, name => imports[name], (fn, ms) => timers.set(fn, ms) && fn, fn => timers.delete(fn), { arch }
        );
        return exports;
    }
    imports["@server/lib/ProcessSpawner"] = load("lib/ProcessSpawner");
    imports["@server/managers/cloudflareManager"] = load("managers/cloudflareManager/index");
    imports["../proxy"] = load("services/proxyServices/proxy");
    const { CloudflareService } = load("services/proxyServices/cloudflareService/index");
    const service = new CloudflareService();
    const tick = () => {
        const timer = [...timers.keys()].find(fn => timers.get(fn) === 300000);
        assert.ok(timer);
        timers.delete(timer);
        return timer();
    };
    const start = async () => {
        const pending = service.start();
        children[0].announce(first);
        await pending;
    };
    // Fires the spawner's delayed restart of a crashed daemon
    const respawn = () => {
        const timer = [...timers.keys()].find(fn => timers.get(fn) === 1000);
        assert.ok(timer);
        timers.delete(timer);
        return timer();
    };
    return { service, children, config, timers, axios, tick, start, respawn, server };
}

test("stop suppresses signal respawn and old output, while a real crash still republishes", async () => {
    const { service, children, config, timers, start, respawn } = fixture();
    await start();
    await service.disconnect();
    assert.equal(children.length, 1);
    assert.equal(timers.size, 0);
    const pending = service.start();
    await new Promise(setImmediate);
    children[1].announce(second);
    await pending;
    children[0].announce(first);
    assert.equal(service.url, second);
    children[1].emit("exit", 1);
    assert.equal(children.length, 2, "a crashed daemon is not respawned immediately");
    respawn();
    assert.equal(children.length, 3);
    children[2].announce(first);
    assert.equal(config.server_address, first);
    assert.equal(service.manager.listenerCount("new-url"), 1);
    assert.equal(timers.size, 1);
});

test("healthy tunnel repairs a stale published address without rotating", async () => {
    const { children, config, axios, tick, start } = fixture();
    await start();
    config.server_address = second;
    axios.head = async (url, options) => {
        assert.equal(url, first);
        assert.deepEqual(options, { timeout: 10000, maxRedirects: 0, proxy: false });
    };
    await tick();
    assert.equal(config.server_address, first);
    assert.equal(children.length, 1);
});

test("persistent missing DNS renews once and publishes the replacement", async () => {
    const { children, config, axios, tick, start } = fixture();
    await start();
    axios.head = async url => {
        if (url !== "https://api.trycloudflare.com") throw { code: "ENOTFOUND" };
    };
    await tick();
    assert.equal(children.length, 1);
    const recovery = tick();
    await new Promise(setImmediate);
    assert.equal(children.length, 2);
    await new Promise(setImmediate);
    children[1].announce(second);
    await recovery;
    assert.equal(config.server_address, second);
    await tick();
    await tick();
    assert.equal(children.length, 2);
});

test("a failed renewal does not set the cooldown and retries on the next health check", async () => {
    const { service, children, config, axios, tick, start } = fixture();
    await start();
    axios.head = async url => {
        if (url !== "https://api.trycloudflare.com") throw { code: "ENOTFOUND" };
    };

    await tick();
    const renewal = tick();
    await new Promise(setImmediate);
    assert.equal(children.length, 2);
    children[1].stderr.emit("data", "failed to request quick Tunnel: temporary failure");
    await renewal;
    assert.equal(service.url, first);
    assert.equal(config.server_address, first);

    const retry = tick();
    await new Promise(setImmediate);
    assert.equal(children.length, 3);
    children[2].announce(second);
    await retry;
    assert.equal(config.server_address, second);
});

test("transient failure, origin errors and offline control do not renew", async () => {
    const { children, axios, tick, start } = fixture();
    await start();
    for (const error of [{ code: "ENOTFOUND" }, null, { response: { status: 502 } },
        { code: "ETIMEDOUT" }, { code: "ENOTFOUND" }, { code: "ENOTFOUND" }]) {
        axios.head = async () => { if (error) throw error; };
        await tick();
    }
    assert.equal(children.length, 1);
});

test("a probe finishing after disconnect cannot publish or restart", async () => {
    const { children, service, config, timers, axios, tick, start } = fixture();
    await start();
    config.server_address = second;
    axios.head = () => service.disconnect();
    await tick();
    assert.equal(config.server_address, second);
    assert.equal(children.length, 1);
    assert.equal(timers.size, 0);
});

test("rate limiting and switching providers prevent recovery after a Cloudflare 530", async () => {
    const { service, children, config, axios, tick, start } = fixture();
    await start();
    let controls = 0;
    axios.head = async url => {
        if (url === first) throw { response: { status: 530 } };
        if (++controls === 2) config.proxy_service = "Other";
    };
    service.manager.isRateLimited = true;
    await tick();
    await tick();
    assert.equal(children.length, 1);
    service.manager.isRateLimited = false;
    await tick();
    assert.equal(controls, 2);
    assert.equal(children.length, 1);
});

test("a clean reconnect keeps the listener for subsequent daemon URL changes", async () => {
    const { service, children, config, start, respawn } = fixture();
    await start();
    children[0].kill = () => children[0].emit("exit", 0);
    await service.disconnect();
    const pending = service.start();
    await new Promise(setImmediate);
    children[1].announce(second);
    await pending;
    children[1].emit("exit", 1);
    respawn();
    children[2].announce(first);
    assert.equal(config.server_address, first);
});

test("a daemon that keeps crashing is restarted with an increasing delay", async () => {
    const { children, timers, start } = fixture();
    await start();
    const delays = [];
    for (let i = 0; i < 8; i += 1) {
        children.at(-1).emit("exit", 1);
        const [timer, delay] = [...timers].find(([, ms]) => ms !== 300000);
        delays.push(delay);
        timers.delete(timer);
        timer();
    }
    assert.deepEqual(delays, [1000, 2000, 4000, 8000, 16000, 32000, 60000, 60000]);
});

test("running out of restart attempts retries later instead of relaunching the app", async () => {
    const { service, children, timers, server, config } = fixture();
    let attempts = 0;
    const failing = setInterval(() => {
        if (children.length === attempts) return;
        attempts = children.length;
        children.at(-1).stderr.emit("data", "failed to request quick Tunnel: no such host");
    }, 1);
    const results = await Promise.all([service.restart(), service.restart()]);
    clearInterval(failing);
    assert.deepEqual(results, [false, false]);
    assert.equal(children.length, 10, "overlapping restarts share the same attempts");
    assert.equal(server.relaunches, 0);

    const retry = [...timers.keys()].find(fn => timers.get(fn) === 300000);
    assert.ok(retry, "a retry is scheduled");
    const retrying = retry();
    await new Promise(setImmediate);
    children.at(-1).announce(first);
    await retrying;
    assert.equal(config.server_address, first);
});

test("only Intel Macs older than macOS 12 use the legacy daemon", async () => {
    for (const [options, folder] of [
        [{ isMinMonterey: false }, "x86-legacy"],
        [{ isMinMonterey: true }, "x86"],
        [{ isMinMonterey: false, arch: "arm64" }, "arm64"],
        [{ isMinMonterey: true, arch: "arm64" }, "arm64"]
    ]) {
        const { children, start } = fixture(options);
        await start();
        assert.equal(children[0].command.split(/[\\/]/).at(-2), folder);
    }
    for (const folder of ["x86-legacy", "x86", "arm64"]) {
        const daemon = join(__dirname, "../appResources/macos/daemons/cloudflare", folder, "cloudflared");
        assert.ok(existsSync(daemon), `${folder} daemon is bundled`);
    }
});

test("a daemon that macOS can't launch fails right away instead of timing out", async () => {
    const { service, children } = fixture();
    const pending = service.start();
    children[0].stderr.emit("data", "dyld: Symbol not found: _SecTrustCopyCertificateChain");
    await assert.rejects(pending, err => /does not support this version of macOS/.test(String(err)));
});
