import fs from "fs";
import { MultiFileWatcher } from "@server/lib/MultiFileWatcher";
import { Loggable } from "@server/lib/logging/Loggable";
import { IMessageCache, IMessagePoller } from "../pollers";
import { MessageRepository } from "..";
import { waitMs } from "@server/helpers/utils";
import { Server } from "@server";

const ONE_DAY_MS = 1000 * 60 * 60 * 24;

// Messages writes to the DB in bursts, so let a burst finish before querying
const DEBOUNCE_MS = 500;

const MIN_POLL_INTERVAL_MS = 500;

export class IMessageListener extends Loggable {
    tag = "IMessageListener";

    stopped: boolean;

    filePaths: string[];

    watcher: MultiFileWatcher;

    repo: MessageRepository;

    pollers: IMessagePoller[];

    cache: IMessageCache;

    lastCheck = 0;

    private pollIntervalMs: number;

    private pollTimer: NodeJS.Timeout = null;

    private isChecking = false;

    private hasPendingChange = false;

    private lastSignature: string = null;

    constructor({
        filePaths,
        repo,
        cache,
        pollIntervalMs = 1000
    }: {
        filePaths: string[];
        repo: MessageRepository;
        cache: IMessageCache;
        pollIntervalMs?: number;
    }) {
        super();

        this.filePaths = filePaths;
        this.repo = repo;
        this.pollers = [];
        this.cache = cache;
        this.stopped = false;
        this.pollIntervalMs = Math.max(pollIntervalMs || 0, MIN_POLL_INTERVAL_MS);
    }

    stop() {
        this.stopped = true;
        clearInterval(this.pollTimer);
        this.pollTimer = null;
        this.watcher?.stop();
        this.removeAllListeners();
    }

    addPoller(poller: IMessagePoller) {
        this.pollers.push(poller);
    }

    // The WAL doesn't always exist (SQLite deletes it when the last connection closes)
    private getStats(): fs.Stats[] {
        const stats: fs.Stats[] = [];
        for (const filePath of this.filePaths) {
            try {
                stats.push(fs.statSync(filePath));
            } catch {
                // The file can disappear between polls, e.g. a checkpoint deleting the WAL
            }
        }
        return stats;
    }

    // Changes whenever something is written to the DB
    private getSignature(): string {
        return this.getStats()
            .map(i => `${i.ino}:${i.size}:${i.mtimeMs}`)
            .join("|");
    }

    getEarliestModifiedDate() {
        return new Date(Math.min(Date.now(), ...this.getStats().map(i => i.mtimeMs)));
    }

    async start() {
        this.lastCheck = this.getEarliestModifiedDate().getTime() - 60000;
        this.stopped = false;
        this.lastSignature = this.getSignature();

        // Perform an initial poll to kinda seed the cache.
        // We'll use the earliest modified date of the files to determine the initial poll date.
        // We'll also subtract 1 minute just to pre-load the cache with a little bit of data.
        await this.poll(new Date(this.lastCheck), false);
        if (this.stopped) return;

        this.watcher = new MultiFileWatcher(this.filePaths);
        this.watcher.on("change", () => this.handleChange());
        this.watcher.on("error", error => {
            this.log.error(`Failed to watch database files: ${this.filePaths.join(", ")}`);
            this.log.debug(`Error: ${error}`);
        });

        this.watcher.start();

        // File events get missed, and stop for good once the WAL is deleted & recreated.
        // Comparing the file stats is cheap, and only queries the DB if something was written.
        this.pollTimer = setInterval(() => {
            try {
                if (this.getSignature() !== this.lastSignature) this.handleChange();
            } catch (ex: any) {
                this.log.debug(`Failed to check the database files for changes: ${ex?.message ?? String(ex)}`);
            }
        }, this.pollIntervalMs);
    }

    /**
     * Checks for new data, one check at a time. A change that comes in during
     * a check might not be part of it, so that triggers another one afterwards.
     */
    async handleChange() {
        this.hasPendingChange = true;
        if (this.isChecking) return;
        this.isChecking = true;

        try {
            while (this.hasPendingChange && !this.stopped) {
                await waitMs(DEBOUNCE_MS);
                if (this.stopped) return;

                this.hasPendingChange = false;
                this.lastSignature = this.getSignature();
                await this.check();
            }
        } catch (error) {
            this.log.error(`Error handling change event: ${error}`);
        } finally {
            this.isChecking = false;
        }
    }

    private async check() {
        const now = Date.now();
        let prevTime = this.lastCheck;

        if (prevTime <= 0 || prevTime > now) {
            this.log.debug(`Previous time is invalid (${prevTime}), setting to now...`);
            prevTime = now;
        } else if (now - prevTime > ONE_DAY_MS) {
            this.log.debug(`Previous time is > 24 hours ago, setting to 24 hours ago...`);
            prevTime = now - ONE_DAY_MS;
        }

        await this.poll(new Date(prevTime - 30000));
        this.lastCheck = now;

        this.cache.trimCaches();
        Server().messageManager?.prune();
    }

    async poll(after: Date, emitResults = true) {
        for (const poller of this.pollers) {
            const results = await poller.poll(after);

            if (emitResults) {
                for (const result of results) {
                    this.emit(result.eventType, result.data);
                    await waitMs(10);
                }
            }
        }
    }
}
