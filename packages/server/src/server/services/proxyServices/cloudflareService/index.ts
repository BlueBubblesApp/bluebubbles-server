import axios from "axios";
import { Server } from "@server";
import { CloudflareManager } from "@server/managers/cloudflareManager";
import { Proxy } from "../proxy";

const HEALTH_CHECK_INTERVAL_MS = 1000 * 60 * 5;
const MIN_RENEWAL_INTERVAL_MS = 1000 * 60 * 60;

export class CloudflareService extends Proxy {
    tag = "CloudflareService";

    manager: CloudflareManager;

    connectPromise: Promise<string>;

    lastError: string;

    private healthTimer: NodeJS.Timeout = null;

    private nextRenewal = 0;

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

    canRetry(): boolean {
        // The manager reconnects by itself once the rate limit is over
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

                // Proxy.start() publishes the initial URL, but the daemon also
                // gets a new one when it's restarted after crashing.
                if (this.connectPromise || !this.canStart()) return;

                try {
                    await this.applyAddress(url);
                } catch (ex: any) {
                    this.log.warn(`Failed to publish the new Cloudflare address: ${ex?.message ?? String(ex)}`);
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

    /**
     * Periodically checks that the tunnel is reachable at the address we've published.
     * Quick tunnels can expire on Cloudflare's end while the daemon still thinks it's connected.
     */
    private monitor(url: string, failures = 0) {
        clearTimeout(this.healthTimer);
        if (!/^https:\/\/[a-z0-9-]+\.trycloudflare\.com$/i.test(url)) return;

        const timer = setTimeout(async () => {
            // Anything could have changed while waiting on a request
            const isCurrent = () => this.healthTimer === timer && this.url === url && this.canStart();
            if (!isCurrent()) return;

            const options = { timeout: 10000, maxRedirects: 0, proxy: false as const };
            let failureCount = failures;
            try {
                await axios.head(url, options);
                failureCount = 0;
                if (isCurrent() && Server().repo.getConfig("server_address") !== url) await this.applyAddress(url);
            } catch (ex: any) {
                // Only these mean the tunnel itself is gone. Timeouts and other errors can be temporary.
                const isGone = ex?.code === "ENOTFOUND" || ex?.response?.status === 530;
                failureCount = isGone ? failureCount + 1 : 0;
            }

            if (isCurrent() && failureCount >= 2 && Date.now() >= this.nextRenewal) await this.renew(isCurrent);
            if (isCurrent()) this.monitor(url, failureCount);
        }, HEALTH_CHECK_INTERVAL_MS);
        this.healthTimer = timer;
    }

    private async renew(isCurrent: () => boolean) {
        try {
            // If this isn't reachable either, it's our connection that's down, not the tunnel
            await axios.head("https://api.trycloudflare.com", {
                timeout: 10000,
                maxRedirects: 0,
                proxy: false,
                validateStatus: code => code < 500
            });

            const isBusy = this.connectPromise || this.manager.isRateLimited || this.manager.isRestarting;
            if (!isCurrent() || isBusy) return;

            this.nextRenewal = Date.now() + MIN_RENEWAL_INTERVAL_MS;
            this.log.info("The Cloudflare tunnel is no longer reachable. Creating a new one...");
            await this.start();
        } catch (ex: any) {
            this.log.debug(`Failed to renew the Cloudflare tunnel: ${ex?.message ?? String(ex)}`);
        }
    }

    /**
     * Disconnect from Cloudflare
     */
    async disconnect(): Promise<void> {
        if (this.connectPromise) {
            this.connectPromise = null;
        }

        clearTimeout(this.healthTimer);
        this.healthTimer = null;

        try {
            if (this.manager) {
                await this.manager.stop();
            }
        } finally {
            this.url = null;
        }
    }
}
