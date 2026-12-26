import * as path from "path";
import { FileSystem } from "@server/fileSystem";
import { Server } from "@server";
import { isMinMonterey } from "@server/env";
import { isEmpty, isNotEmpty, waitMs } from "@server/helpers/utils";
import { Loggable } from "@server/lib/logging/Loggable";
import { ProcessSpawner } from "@server/lib/ProcessSpawner";

// Current cloudflared releases need a function added in macOS 12, so they can't launch on anything older.
// Older Intel Macs get a release that still targets macOS 10.13.
const getDaemonFolder = () => {
    if (process.arch === "arm64") return "arm64";
    return isMinMonterey ? "x86" : "x86-legacy";
};

export class CloudflareManager extends Loggable {
    tag = "CloudflareManager";

    daemonPath = path.join(
        FileSystem.resources, "macos", "daemons", "cloudflare", getDaemonFolder(), "cloudflared");

    // Use a default (empty) config file so we don't interfere with the default CF install (if any)
    cfgPath = path.join(FileSystem.resources, "macos", "daemons", "cloudflare", "cloudflared-config.yml");

    pidPath = path.join(FileSystem.resources, "macos", "daemons", "cloudflare", "cloudflare.pid");

    proc: ProcessSpawner;

    currentProxyUrl: string;

    isRestarting = false;

    isRateLimited = false;

    private proxyUrlRegex = /INF \|\s{1,}(https:\/\/[^\s]+)\s{1,}\|/m;

    async start(): Promise<string> {
        if (this.isRateLimited) {
            throw new Error("Cloudflare is rate limiting your requests. Waiting 1 hour... If you do not wawnt to wait 1 hour, fully restart the server.");
        }

        try {
            this.emit("started");
            return this.connectHandler();
        } catch (ex) {
            this.log.error(`Failed to run Cloudflare daemon! ${ex.toString()}`);
            this.emit("error", ex);
        }

        return null;
    }

    private async connectHandler(): Promise<string> {
        let cleanup: () => void;
        // eslint-disable-next-line no-async-promise-executor
        return new Promise<string>(async (resolve, reject) => {
            try {
                const port = Server().repo.getConfig("socket_port") as string;
                if (this.proc && !this.proc?.process?.killed) {
                    this.log.debug("Cloudflare Tunnel already running. Stopping...");
                    await this.stop();
                }

                this.log.debug("Starting Cloudflare Tunnel...");
                const proc: ProcessSpawner = new ProcessSpawner({
                    command: this.daemonPath,
                    args: [
                        'tunnel',
                        '--url', `localhost:${port}`,
                        '--config', this.cfgPath,
                        '--pidfile', this.pidPath
                    ],
                    verbose: true,
                    logTag: "CloudflareDaemon",
                    onOutput: (data) => {
                        // Ignore anything a replaced process says while it's shutting down
                        if (this.proc === proc) this.handleData(data);
                    },
                    restartOnNonZeroExit: true,
                    restartOnNonZeroExitCondition: (_) => this.proc === proc && !this.isRateLimited,
                    waitForExit: false,
                    storeOutput: false
                });

                this.proc = proc;

                const onError = (err: any) => {
                    // Ignore certain errors
                    if (typeof err === "string" && err.includes("Thank you for trying Cloudflare Tunnel.")) return;
                    reject(err);
                };

                const timeout = setTimeout(() => {
                    reject(new Error("Failed to connect to Cloudflare after 2 minutes..."));
                }, 1000 * 60 * 2); // 2 minutes

                this.once("new-url", resolve);
                this.on("error", onError);
                cleanup = () => {
                    clearTimeout(timeout);
                    this.off("new-url", resolve);
                    this.off("error", onError);
                };

                await proc.execute();
            } catch (ex) {
                reject(ex);
            }
        }).finally(() => cleanup?.());
    }

    async stop() {
        this.currentProxyUrl = null;

        const proc = this.proc;
        this.proc = null;
        await proc?.kill();
    }

    setProxyUrl(url: string) {
        if (isEmpty(url) || !url.startsWith("https://") || url === this.currentProxyUrl) return;
        this.log.info(`Setting Cloudflare Proxy URL: ${url}`);
        this.currentProxyUrl = url;
        this.emit("new-url", this.currentProxyUrl);
    }

    async handleData(chunk: any) {
        const data: string = chunk.toString();
        if (data.includes("connect: bad file descriptor")) {
            this.log.debug("Failed to connect to Cloudflare's servers! Please make sure your Mac is up to date");
            return;
        }

        const error = this.detectError(data);
        if (error) this.emitError(error);

        this.detectNewUrl(data);
        this.detectMaxConnectionRetries(data);
    }

    private detectError(data: string): string | null {
        if (data.includes('Symbol not found')) {
            // macOS refused to launch the daemon, so it'll never get as far as printing a URL
            return 'The bundled Cloudflare daemon does not support this version of macOS! ' +
                'Please update macOS or select a different proxy service.';
        } else if (data.includes('no such host')) {
            return 'Unable to resolve api.trycloudflare.com! Ensure that your Mac has internet access and that any networking tools you use are not blocking the hostname.';
        } else if (data.includes("context deadline exceeded")) {
            return "Failed to connect to Cloudflare's servers! Connection timed out. Please check your internet connection and try again.";
        } else if (data.includes("connect: bad file descriptor")) {
            return "Failed to connect to Cloudflare's servers! Please make sure your Mac is up to date";
        } else if (data.includes('failed to request quick Tunnel: ')) {
            return data.split('failed to request quick Tunnel: ')[1];
        } else if (data.includes('quick tunnel provisioning failed with status 429')) {
            this.backOffFromProvisioning();
            return 'Cloudflare is rate limiting your requests. Waiting 1 hour...';
        } else if (data.includes('quick tunnel provisioning failed')) {
            // Newer cloudflared releases report any other rejected provisioning request this way
            // (non-2xx status, or a 2xx carrying errors). Back off rather than letting the
            // spawner restart the daemon straight into the same failure.
            const reason = data.split('quick tunnel provisioning failed')[1].replace(/^\s*(with\s+)?:?\s*/, '').trim();
            this.backOffFromProvisioning();
            return `Cloudflare failed to create a tunnel${isNotEmpty(reason) ? ` (${reason})` : ''}. Waiting 1 hour...`;
        } else if (data.includes('failed to unmarshal quick Tunnel')) {
            // Older cloudflared releases reported a rate limit (a non-JSON 429) this way
            this.backOffFromProvisioning();
            return 'Cloudflare is rate limiting your requests. Waiting 1 hour...';
        }

        return null;
    }

    private backOffFromProvisioning() {
        if (this.isRateLimited) return;
        this.isRateLimited = true;
        this.stop();
        waitMs(1000 * 60 * 60).then(() => {
            this.isRateLimited = false;

            // Let the service reconnect, since it knows if Cloudflare is still the selected proxy
            this.isRestarting = true;
            this.emit("needs-restart", true);
        });
    }

    private detectNewUrl(data: string) {
        const urlMatches = data.match(this.proxyUrlRegex);
        if (isNotEmpty(urlMatches)) this.setProxyUrl(urlMatches[1]);
    }

    private detectMaxConnectionRetries(data: string) {
        if (this.isRestarting) return;
        if (data.includes("Retrying connection in up to ")) {
            try {
                const splitData = data.split("Retrying connection in up to ")[1];
                const secSplit = splitData.split(" ")[0].replace("s", "").trim();

                // Cloudflare will retry every 1, 2, 4, 8, and 16 seconds (when retry count is 5, by default)
                // The retry count is set to 6, so it goes: 1, 2, 4, 8, 16, 32
                const retrySec = Number.parseInt(secSplit, 10);
                if (!isNaN(retrySec)) {
                    this.log.debug(`Detected Cloudflare retry in ${retrySec} seconds...`);
                    if (retrySec >= 32) {
                        this.isRestarting = true;

                        this.log.debug("Cloudflare reached its max connection retries. Restarting proxy service...");
                        this.emit("needs-restart", true);
                    }
                }
            } catch (ex) {
                // Don't do anything
            }
        }
    }

    emitError(err: any) {
        // An "error" event without a listener throws, and there's only a listener while connecting
        if (this.listenerCount("error") > 0) {
            this.emit("error", err);
        } else {
            this.log.debug(`Cloudflare daemon error: ${String(err)}`);
        }
    }
}
