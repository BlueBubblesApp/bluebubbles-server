import { safeTrim } from "@server/helpers/utils";
import { Server } from "@server";

// Counting is synchronous, so on a big chat.db it freezes the whole server
// for as long as it takes. Clients re-request these often, so reuse the results.
const TOTALS_CACHE_MS = 1000 * 60;
type TotalsCacheEntry = { expiresAt?: number; count?: number; pending?: Promise<number> };
const totalsCache = new Map<string, TotalsCacheEntry>();

const cachedCount = async (key: string, getCount: () => Promise<number>): Promise<number> => {
    const cached = totalsCache.get(key);
    if (cached?.pending) return cached.pending;
    if (cached && cached.expiresAt > Date.now()) return cached.count;

    const pending = (async () => getCount())();
    totalsCache.set(key, { pending });

    try {
        const count = await pending;
        totalsCache.set(key, { expiresAt: Date.now() + TOTALS_CACHE_MS, count });
        return count;
    } catch (ex) {
        if (totalsCache.get(key)?.pending === pending) totalsCache.delete(key);
        throw ex;
    }
};

const cachedMediaCount = (mediaType: "image" | "video" | "location") =>
    cachedCount(
        mediaType,
        async () => (await Server().iMessageRepo.getMediaCounts({ mediaType }))[0].media_count
    );

export class ServerInterface {
    static async getDatabaseTotals({ only = ["handle", "message", "chat", "attachment"] }: { only?: string[] } = {}) {
        // If an element ends with an 's', remove it.
        // Also, make them all lower-cased
        const items = only.map(e =>
            e.toLowerCase().substring(e.length - 1, e.length) === "s"
                ? safeTrim(e.substring(0, e.length - 1).toLowerCase())
                : safeTrim(e.toLowerCase())
        );

        const results: any = {};
        if (items.includes("handle")) {
            results.handles = await cachedCount("handle", () => Server().iMessageRepo.getHandleCount());
        }
        if (items.includes("message")) {
            results.messages = await cachedCount("message", () => Server().iMessageRepo.getMessageCount());
        }
        if (items.includes("chat")) {
            results.chats = await cachedCount("chat", () => Server().iMessageRepo.getChatCount());
        }
        if (items.includes("attachment")) {
            results.attachments = await cachedCount("attachment", () => Server().iMessageRepo.getAttachmentCount());
        }

        return results;
    }

    static async getMediaTotals({ only = ["image", "video", "location", "other"] }: { only?: string[] } = {}) {
        // If an element ends with an 's', remove it.
        // Also, make them all lower-cased
        const items = only.map(e =>
            e.toLowerCase().substring(e.length - 1, e.length) === "s"
                ? safeTrim(e.substring(0, e.length - 1).toLowerCase())
                : safeTrim(e.toLowerCase())
        );

        const results: any = {};
        if (items.includes("image")) {
            results.images = await cachedMediaCount("image");
        }
        if (items.includes("video")) {
            results.videos = await cachedMediaCount("video");
        }
        if (items.includes("location")) {
            results.locations = await cachedMediaCount("location");
        }

        return results;
    }

    static async getMediaTotalsByChat({ only = ["image", "video", "location"] }: { only?: string[] } = {}) {
        // If an element ends with an 's', remove it.
        // Also, make them all lower-cased
        const items = only.map(e =>
            e.toLowerCase().substring(e.length - 1, e.length) === "s"
                ? safeTrim(e.substring(0, e.length - 1).toLowerCase())
                : safeTrim(e.toLowerCase())
        );

        const results: any = {};

        // Helper for adding counts to the results
        const addToResults = (result: any[], identifier: string) => {
            for (const i of result) {
                const totals: any = {};
                for (const cat of items) {
                    totals[`${cat}s`] = results[i.chat_guid]?.totals[`${cat}s`] ?? 0;
                }

                if (!Object.keys(results).includes(i.chat_guid)) {
                    results[i.chat_guid] = {
                        chatGuid: i.chat_guid,
                        groupName: i.group_name,
                        totals
                    };
                }

                results[i.chat_guid].totals[identifier] = i.media_count;
            }
        };

        if (items.includes("image")) {
            const res = await Server().iMessageRepo.getMediaCountsByChat({ mediaType: "image" });
            addToResults(res, "images");
        }
        if (items.includes("video")) {
            const res = await Server().iMessageRepo.getMediaCountsByChat({ mediaType: "video" });
            addToResults(res, "videos");
        }
        if (items.includes("location")) {
            const res = await Server().iMessageRepo.getMediaCountsByChat({ mediaType: "location" });
            addToResults(res, "locations");
        }

        return Object.values(results);
    }
}
