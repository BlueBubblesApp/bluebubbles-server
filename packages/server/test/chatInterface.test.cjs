const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const test = require("node:test");
const ts = require("typescript");

const loadChatInterface = server => {
    const source = fs.readFileSync(path.join(__dirname, "../src/server/api/interfaces/chatInterface.ts"), "utf8");
    const { outputText } = ts.transpileModule(source, {
        compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020, esModuleInterop: true }
    });
    const imports = {
        fs,
        "@server": { Server: () => server },
        "@server/env": { isMinVentura: true },
        "@server/events": { CHAT_READ_STATUS_CHANGED: "chat-read-status-changed" },
        "@server/helpers/utils": { checkPrivateApiStatus() {} },
        "../serializers/ChatSerializer": { ChatSerializer: { serialize: async ({ chat }) => ({ guid: chat.guid }) } },
        "../serializers/MessageSerializer": {
            MessageSerializer: { serialize: async ({ message }) => ({ dateCreated: message.dateCreated.getTime() }) }
        }
    };
    const exports = {};
    new Function("exports", "require", outputText)(exports, name => imports[name] ?? {});
    return exports.ChatInterface;
};

test("marking a chat as read or unread doesn't wait for notifications to be delivered", { timeout: 2000 }, async () => {
    const calls = [];
    const ChatInterface = loadChatInterface({
        log() {},
        privateApi: {
            chat: {
                markRead: async guid => calls.push(["read", guid]),
                markUnread: async guid => calls.push(["unread", guid])
            }
        },
        emitMessage: (type, data) => {
            calls.push([type, data.read]);
            return new Promise(() => {});
        }
    });

    await ChatInterface.markRead("chat");
    await ChatInterface.markUnread("chat");
    assert.deepEqual(calls, [
        ["read", "chat"],
        ["chat-read-status-changed", true],
        ["unread", "chat"],
        ["chat-read-status-changed", false]
    ]);
});

test("sorting by last message applies to all chats, not just the requested page", async () => {
    // The most recently active chats have the lowest ROWIDs, so the DB returns them last
    const chats = [5, 4, 3, 2, 1].map(id => ({ guid: `chat-${id}` }));
    const lastMessages = { "chat-1": 500, "chat-2": 400, "chat-4": 300, "chat-5": 200 };
    const ChatInterface = loadChatInterface({
        iMessageRepo: {
            getChats: async ({ withLastMessage, offset, limit }) => {
                if (withLastMessage) {
                    const withMessages = chats.filter(({ guid }) => lastMessages[guid]);
                    const add = ({ guid }) => ({ guid, messages: [{ dateCreated: new Date(lastMessages[guid]) }] });
                    return [withMessages.map(add), withMessages.length];
                }

                const start = offset ?? 0;
                return [chats.slice(start, limit != null ? start + limit : undefined), chats.length];
            }
        }
    });

    const page = async params => {
        const [results, total] = await ChatInterface.get(params);
        assert.equal(total, 5);
        return results.map(({ guid }) => guid);
    };
    assert.deepEqual(await page({ withLastMessage: true, limit: 2 }), ["chat-1", "chat-2"]);
    assert.deepEqual(await page({ withLastMessage: true, limit: 2, offset: 2 }), ["chat-4", "chat-5"]);
    assert.deepEqual(await page({ withLastMessage: true, limit: 2, offset: 4 }), ["chat-3"]);
    assert.deepEqual(await page({ withLastMessage: false, limit: 2 }), ["chat-5", "chat-4"]);
});
