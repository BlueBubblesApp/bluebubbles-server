import axios from "axios";
import { Server } from "@server";
import { CloudflareManager } from "@server/managers/cloudflareManager";
import { Proxy } from "../proxy";

export class CloudflareService extends Proxy {
    tag = "CloudflareService";

    manager: CloudflareManager;

    connectPromise: Promise<string>;

    lastError: string;

    private healthTimer: NodeJS.Timeout;

    private nextRecovery = 0;

    constructor() {
        super({
            name: "Cloudflare",
            autoRefresh: false
        });
    }

    /**
     * Helper for checking if we are connected
     */
    isConnected(): boolean {
        return this.url !== null;
    }

    async checkForError(log: string, _: any = null): Promise<boolean> {
        return this.lastError === log;
    }

    async shouldRelaunch(): Promise<boolean> {
        return !this.manager?.isRateLimited;
    }

    /**
     * Sets up a connection to the Cloudflare servers, opening a secure
     * tunnel between the internet and your Mac (iMessage server)
     */
    async connect(): Promise<string> {
        if (this.connectPromise) {
            this.log.debug("Already connecting to Cloudflare. Waiting for connection to complete.");
            return this.connectPromise;
        }

        try {
            this.connectPromise = this._connect();
            this.url = await this.connectPromise;
            this.connectPromise = null;
            return this.url;
        } catch (ex: any) {
            this.connectPromise = null;
            this.log.info(`Failed to connect to Cloudflare! Error: ${ex.toString()}`);
            throw ex;
        }
    }

    async _connect(): Promise<string> {
        // Create the connection (and its listeners) only once. Re-attaching
        // listeners on every _connect() call would leak them onto the same
        // manager instance whenever connect() is invoked again.
        if (!this.manager) {
            this.manager = new CloudflareManager();

            // When we get a new URL, set the URL and update
            this.manager.on("new-url", async url => {
                this.url = url;

                this.monitor(url);
                // Proxy.start publishes the initial URL. A daemon respawn bypasses start.
                if (!this.connectPromise && this.canStart()) {
                    try {
                        await this.applyAddress(url);
                    } catch (error) {
                        this.log.warn(`Failed to publish Cloudflare address: ${error}`);
                    }
                }
            });

            this.manager.on("needs-restart", async _ => {
                try {
                    await this.restart();
                } catch (ex) {
                    // Don't do anything
                } finally {
                    this.manager.isRestarting = false;
                }
            });
        }

        this.url = await this.manager.start();
        return this.url;
    }

    private monitor(url: string, failures = 0) {
        clearTimeout(this.healthTimer);
        if (!/^https:\/\/[a-z0-9-]+\.trycloudflare\.com$/i.test(url)) return;

        const timer = setTimeout(async () => {
            const active = () => this.healthTimer === timer && this.url === url && this.canStart();
            if (!active()) return;

            // No credentials or redirects. Allow time for initial DNS propagation.
            const options = { timeout: 10000, maxRedirects: 0, proxy: false as const };
            try {
                await axios.head(url, options);
                failures = 0;
                if (active() && Server().repo.getConfig("server_address") !== url) await this.applyAddress(url);
            } catch (err: any) {
                // Do not rotate on timeouts, origin errors or a general network outage.
                const stale = err.code === "ENOTFOUND" || err.response?.status === 530;
                failures = stale ? failures + 1 : 0;
            }

            if (active() && failures >= 2 && Date.now() >= this.nextRecovery) {
                try {
                    // Confirm the provisioning host is reachable before retiring the current tunnel.
                    await axios.head("https://api.trycloudflare.com", { ...options, validateStatus: code => code < 500 });
                    if (active() && !this.connectPromise && !this.manager.isRateLimited && !this.manager.isRestarting) {
                        this.nextRecovery = Date.now() + 60 * 60 * 1000;
                        this.log.warn("Cloudflare tunnel address repeatedly unreachable. Renewing tunnel.");
                        await this.start();
                    }
                } catch (error) {
                    this.log.debug(`Cloudflare tunnel recovery deferred: ${error}`);
                }
            }
            if (active()) this.monitor(url, failures);
        }, 5 * 60 * 1000);
        this.healthTimer = timer;
    }

    /**
     * Disconnect from Cloudflare
     */
    async disconnect(): Promise<void> {
        if (this.connectPromise) {
            this.connectPromise = null;
        }

        try {
            if (this.manager) {
                clearTimeout(this.healthTimer);
                this.healthTimer = null;
                await this.manager.stop();
            }
        } finally {
            this.url = null;
        }
    }
}
