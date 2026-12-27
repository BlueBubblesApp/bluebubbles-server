<a name="readme-top"></a>

<div align="center">

<img src="Artwork/Icons/macos/dock-icon.png" height="120" alt="BlueBubbles icon">

<h1>BlueBubbles Server</h1>

**Use iMessage on Android, Windows and Linux,<br>through a Mac you already own.**

[![macOS 14 or later][badge-macos]](#environment-support) [![Apple silicon and Intel][badge-universal]](#environment-support) [![Latest release][badge-release]][releases] [![Discord][badge-discord]][discord] [![License][badge-license]](LICENSE.md)

[Download][downloads] · [Documentation][docs] · [Discord][discord] · [Report a bug][issues]

<img src="docs/images/readme/home.png" width="900" alt="The BlueBubbles Server home screen">

</div>

<details>
<summary><kbd>Table of contents</kbd></summary>

- [What is BlueBubbles](#what-is-bluebubbles)
- [A real Mac, not an imitation](#a-real-mac-not-an-imitation)
- [No data collection](#no-data-collection)
- [iMessage features](#imessage-features)
- [More than iMessage](#more-than-imessage)
- [Getting started and community](#getting-started-and-community)
- [Environment support](#environment-support)
- [Ecosystem](#ecosystem)
- [Questions](#questions)
- [Contributing](#contributing)
- [Sponsors](#sponsors)

</details>

## What is BlueBubbles

BlueBubbles lets you use iMessage on devices Apple doesn't make: Android phones
and Windows and Linux computers. It has two parts. The BlueBubbles app
runs on those devices, and BlueBubbles Server, this project, runs on a Mac you
own.

Apple only makes iMessage for its own devices, so the server uses your Mac as
the go-between. It reads your conversations from Messages on that Mac and sends
what you write through Messages under your own Apple ID. The app connects to
the server, so you keep your blue bubbles, group chats and reactions on whatever
device you're holding.

People use it to keep texting friends with iPhones after switching to Android,
or to answer messages from a Windows or Linux computer at work.

<div align="right">

[![Back to top][back-to-top]](#readme-top)

</div>

## A real Mac, not an imitation

BlueBubbles Server doesn't pretend to be an iPhone or a Mac, and it doesn't talk
to Apple's iMessage servers itself. There's no reverse-engineered connection and
no fake device registered to your Apple ID. Every message goes through the
Messages app on a real Mac you own, signed in the normal way, using Apple's own
Messages frameworks. To Apple, it's an ordinary Mac sending ordinary messages,
because that's what it is.

<div align="right">

[![Back to top][back-to-top]](#readme-top)

</div>

## No data collection

The server collects nothing about you: no analytics, no telemetry, no crash
reports, and no BlueBubbles account. Your messages, contacts and settings stay
on your Mac, and your devices connect to it directly or through a tunnel you
choose.

On its own, the server only ever contacts two places:

- GitHub, once a day, to check for a new version. Setup turns this on, and you
  can turn it off in Settings.
- The BlueBubbles license server, once a day, and only if you've entered a
  license key. It sends the key, the server version and an anonymous ID for the
  Mac.

Everything else, such as Firebase, ntfy, webhooks or a tunnel, runs only after
you set it up, and sends only what you set it up to send, to where you pointed
it.

<div align="right">

[![Back to top][back-to-top]](#readme-top)

</div>

## iMessage features

With no extra setup, the server sends and receives messages and attachments and
starts new conversations.

The rest of iMessage needs the Private API, a small helper the server loads into
Messages. With it you also get:

- **Tapbacks and reactions**: the classic tapbacks, and any emoji as a reaction
- **Replies, mentions and effects**: reply in a thread, mention someone, and send with bubble or screen effects
- **Edit and unsend**: change or take back a message you've sent
- **Typing and read receipts**: send and see typing indicators and read receipts, and mark a chat read or unread
- **Text formatting**: bold, italic, underline and strikethrough
- **Group chats**: create them, rename them, add or remove people, change the photo, or leave
- **Pin, mute and report**: pin and mute conversations, and report spam and junk
- **Stickers and polls**: send stickers and polls
- **Send Later**: Apple's own message scheduling
- **FaceTime**: start calls and FaceTime links from your other devices
- **Find My**: see where friends and devices are, and share your own location
- **Name and photo sharing**: share your name and photo with the people you message

Some of these need a newer version of macOS. The app shows which ones your Mac
supports, and the [macOS compatibility matrix](docs/MACOS_COMPATIBILITY.md)
lists every feature by release. Apple changes Messages from one macOS release to
the next, and BlueBubbles is checked against each release to keep up.

> [!NOTE]
> The Private API requires System Integrity Protection to be turned off on the
> Mac. Everything else in this README works with it on.

<img src="docs/images/readme/settings-private-api.png" width="900" alt="The Private API settings, listing which features this Mac supports">

<div align="right">

[![Back to top][back-to-top]](#readme-top)

</div>

## More than iMessage

#### `1` Push notifications

The server can tell your devices about new messages in three ways, and you can
use more than one.

| | How it works | Good for |
|:--|:--|:--|
| **Firebase** | Google's push service wakes the BlueBubbles app, even when it's closed. | The Android app |
| **ntfy** | The server posts each new message to an ntfy topic, on ntfy.sh or your own ntfy server, and the ntfy app shows it. | Android without Firebase |
| **Live connection** | The app keeps a connection open to the server and hears about each message the moment it arrives. On Android this runs as a foreground service. | The desktop apps, and Android without Firebase |

If you use Firebase, the app sets it up for you with your Google account.

Firebase does one other job. When your server's address changes, as it can with
some tunnels, Firebase is how every BlueBubbles app finds the new one. So you
only need Firebase if you want notifications through it on Android, or if your
address can change. You can skip it if you use the app only on your own
network, or reach the server at an address that stays the same, such as a
Tailscale name or IP or your own domain.

#### `2` Connecting away from home

Your BlueBubbles apps connect to the server, not to the Mac itself. At home they
can reach it over your own network. To use them anywhere else, pick a
connection method: Tailscale, a Cloudflare, ngrok or zrok tunnel, or an address
you manage yourself. Each one carries your apps' connection to the server,
which answers only BlueBubbles requests and asks for your server password.

The app installs and updates the tunnel software for you, and tells your
devices when the server's address changes.

<img src="docs/images/readme/integrations.png" width="900" alt="Integrations: connection methods and notification services">

#### `3` AI assistants

A built-in MCP server lets Claude, Cursor, VS Code, Codex and other assistants
read your conversations and, if you allow it, send messages. Each assistant
gets its own token and permissions, and the app walks you through connecting
it.

These assistants have step-by-step instructions in the app, and any other
assistant that supports MCP over HTTP can connect too.

| | Assistant | Made by | How it connects |
|:-:|:--|:--|:--|
| <img src="docs/images/readme/assistants/claude.png" width="24" alt=""> | **Claude Code** | Anthropic | A command in Terminal |
| <img src="docs/images/readme/assistants/claude.png" width="24" alt=""> | **Claude Desktop** | Anthropic | A bridge built into the server |
| <img src="docs/images/readme/assistants/codex.png" width="24" alt=""> | **Codex** | OpenAI | Its config file |
| <picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/assistants/cursor-dark.png"><img src="docs/images/readme/assistants/cursor-light.png" width="24" alt=""></picture> | **Cursor** | Anysphere | Its MCP settings |
| <img src="docs/images/readme/assistants/vscode.png" width="24" alt=""> | **VS Code** | Microsoft | Its MCP settings |

<img src="docs/images/readme/setup-ai.png" width="900" alt="Setting up an AI assistant">

> [!TIP]
> The MCP server is off until you turn it on, and by default it only accepts
> connections from the Mac itself.

#### `4` Search

On recent versions of macOS, searching your message history finds very little.
BlueBubbles can build its own search index, which stays on the Mac.

<img src="docs/images/readme/setup-search.png" width="900" alt="The message search index">

#### `5` Security

The password and other secrets are kept in the Keychain. An address that keeps
getting the password wrong is blocked, and you get an alert naming it. An
optional audit log records every change and sign-in, and updates are signed and
checked before they install.

<img src="docs/images/readme/settings-security.png" width="900" alt="Security settings">

#### `6` Webhooks

Events are sent to your own URL as they happen, and each webhook picks the
events it wants. Use them to feed messages into home automation or a bot of
your own. Some of what you can get:

| Kind | For example |
|:--|:--|
| Messages | A new message, an edit or unsend, a delivery or read receipt, a send that failed |
| Conversations | Someone typing, a chat marked read, a group renamed, a new group photo, people added or leaving |
| FaceTime | An incoming call, and a call's status changing |
| Find My | A friend's location updating |
| Scheduled messages | One created, changed, sent or failed |
| The server | A new server address, an update downloading or installing |

#### `7` Scheduled messages

Send a message at a set time, or repeat it every hour, day, week, month or
year. The server keeps the message and sends it when the time comes, so it works
on every macOS version the server supports.

On macOS 15 Sequoia and later, your devices can also use Send Later, the
scheduling built into Messages. The two work side by side: Send Later is handed
to Apple ahead of time and goes out even if your Mac is asleep, while the
server's own schedule can repeat and works on any Mac.

| | Scheduled messages | Send Later |
|:--|:--|:--|
| Who keeps the message | The server, on your Mac | Apple, in iMessage |
| macOS | 14 Sonoma and later | 15 Sequoia and later |
| Needs the Private API | No | Yes |
| If the Mac is asleep or off at send time | Sends as soon as the server is running again | Sends on time anyway |
| Repeats | Every hour, day, week, month or year | Once |
| Shows in Messages before it sends | No | Yes, in the conversation |
| Before it sends | Change or cancel it | Change the text or time, send it now, or cancel it |

#### `8` Contacts

The server shares the contacts on your Mac with your devices. That includes
every account you've added to the Mac's Contacts app, such as iCloud, Google or
Outlook, so the people you already know show up by name and photo without
setting anything up again. This matters most for the desktop app on Windows and
Linux. The Android app usually uses the contacts already on your phone.

Contacts you add or edit from a device are saved on the server and shared with
your other devices. The server never changes the Mac's Contacts app, and you can
hide any contact from your devices on the Contacts page.

#### `9` API

An HTTP API with live events for your own scripts and apps. Existing
BlueBubbles apps work with it as they are.

The app has an API reference built in. Open it from the API & Webhooks page to
browse every route and try requests against your own server. It's generated
from the server you're running, so it always matches your version.

<img src="docs/images/readme/api-reference.png" width="900" alt="The built-in API reference">

<div align="right">

[![Back to top][back-to-top]](#readme-top)

</div>

## Getting started and community

You'll need a Mac on macOS 14 Sonoma or later that is signed in to Messages and
can stay on, and the BlueBubbles app on each device you want to use.

1. Download BlueBubbles Server from [bluebubbles.app/downloads][downloads].
2. Open it. Setup asks what you'll use BlueBubbles for and shows only the steps
   that matter for that.
3. Grant the macOS permissions it lists.
4. Scan the QR code with the BlueBubbles app on your phone.

<table>
  <tr>
    <td width="50%"><img src="docs/images/readme/setup-uses.png" alt="Setup asks what the server is for"></td>
    <td width="50%"><img src="docs/images/readme/setup-permissions.png" alt="Setup shows each macOS permission and its status"></td>
  </tr>
</table>

> [!TIP]
> Used the old BlueBubbles server on this Mac? The app offers to bring your
> setup over.

The [documentation][docs] covers each step in more detail. If you get stuck, or
just want to talk with other people running BlueBubbles:

| | |
|:--|:--|
| [![Discord][badge-discord-join]][discord] | Ask questions, get help with setup and follow development. |
| [![Reddit][badge-reddit]][reddit] | Talk about BlueBubbles with other users. |
| [![GitHub issues][badge-issues]][issues] | Report a bug in the server. |

<div align="right">

[![Back to top][back-to-top]](#readme-top)

</div>

## Environment support

The server is one universal app that runs natively on Apple silicon and Intel
Macs. What you get depends on the macOS version on that Mac:

| | macOS 14 Sonoma | macOS 15 Sequoia | macOS 26 Tahoe | macOS 27 Golden Gate |
|:--|:-:|:-:|:-:|:-:|
| Sending and receiving messages and attachments | ✅ | ✅ | ✅ | ✅ |
| Private API: tapbacks, replies, editing, typing, groups, FaceTime, Find My | ✅ | ✅ | ✅ | ✅ |
| Emoji reactions, text formatting, Send Later | | ✅ | ✅ | ✅ |
| Polls, conversation backgrounds, Screen Unknown Senders | | | ✅ | ✅ |

The BlueBubbles apps that connect to the server run on Android, Windows and Linux.

<div align="right">

[![Back to top][back-to-top]](#readme-top)

</div>

## Ecosystem

| Project | What it is | Get it |
|:--|:--|:--|
| **BlueBubbles Server** | This repository. The Mac app your devices connect to. | [Download][downloads] |
| **[BlueBubbles app][client-repo]** | The client for Android, Windows and Linux. | [Google Play][play] · [Microsoft Store][msstore] · [Flathub][flathub] · [Snap Store][snap] |
| **[Documentation][docs]** | Setup guides and troubleshooting. | [docs.bluebubbles.app][docs] |

<div align="right">

[![Back to top][back-to-top]](#readme-top)

</div>

## Questions

<details>
<summary>Do I have to turn off System Integrity Protection?</summary>

No. Without it you can still send and receive messages and attachments. You need
it for the features in the Private API list above, such as reactions, typing
indicators and editing.

</details>

<details>
<summary>Does the Mac have to stay on?</summary>

Yes. It needs to be on, logged in and signed in to Messages. A setting keeps it
from sleeping while the server runs, and the server can start when you log in.

</details>

<details>
<summary>Who else sees my messages?</summary>

The messages themselves stay on your Mac. Notifications sent through Firebase
pass through Google, and a tunnel such as Cloudflare or ngrok relays the
connection between your devices and the Mac. On your home network, the
connection stays on your network.

</details>

## Contributing

Contributions are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) is the guide, and
these are the parts most people need first:

| Guide | What it covers |
|:--|:--|
| [Prerequisites][guide-prereqs] and [setup][guide-setup] | What your Mac needs, and how to build and run the server |
| [Running in development][guide-running] | Running the server from the command line or as the app |
| [Testing][guide-testing] | The test suites and how to run them |
| [Architecture][guide-architecture] | How the code is laid out, and where a new feature goes |
| [Test data][guide-test-data] | Why tests never use real phone numbers or email addresses |

Found a bug? [Open an issue][issues]. Want to talk an idea through first? Ask on
[Discord][discord].

<div align="right">

[![Back to top][back-to-top]](#readme-top)

</div>

## Sponsors

Sponsors help pay for BlueBubbles' development, including the work of keeping
up with each new macOS release. If BlueBubbles is useful to you, you can
sponsor it on GitHub.

<div align="center">

[![Sponsors][badge-sponsors]][sponsors] [![Sponsor BlueBubbles][badge-sponsor-button]][sponsors]

</div>

<div align="right">

[![Back to top][back-to-top]](#readme-top)

</div>

---

Copyright 2026 [BlueBubbles][website]. Licensed under the
[PolyForm Noncommercial License 1.0.0](LICENSE.md) (see
[COMMERCIAL.md](COMMERCIAL.md) for commercial licensing, [CLA.md](CLA.md) for
contributions, and [THIRD_PARTY_LICENSES.txt](THIRD_PARTY_LICENSES.txt) for
third-party notices).

<!-- Links -->

[back-to-top]: https://img.shields.io/badge/-back_to_top-151515?style=flat-square
[badge-discord]: https://img.shields.io/badge/Discord-chat-5865F2?logo=discord&logoColor=white
[badge-discord-join]: https://img.shields.io/badge/Discord-join_us-5865F2?logo=discord&logoColor=white&style=for-the-badge
[badge-issues]: https://img.shields.io/badge/GitHub-issues-181717?logo=github&logoColor=white&style=for-the-badge
[badge-license]: https://img.shields.io/badge/license-PolyForm_Noncommercial-blue
[badge-macos]: https://img.shields.io/badge/macOS-14%2B-blue?logo=apple&logoColor=white
[badge-reddit]: https://img.shields.io/badge/Reddit-r%2FBlueBubbles-FF4500?logo=reddit&logoColor=white&style=for-the-badge
[badge-release]: https://img.shields.io/github/v/release/BlueBubblesApp/bluebubbles-server
[badge-sponsor-button]: https://img.shields.io/badge/Sponsor-BlueBubbles-EA4AAA?logo=githubsponsors&logoColor=white&style=for-the-badge
[badge-sponsors]: https://img.shields.io/github/sponsors/BlueBubblesApp?label=sponsors&logo=githubsponsors&logoColor=white&color=EA4AAA&style=for-the-badge
[badge-universal]: https://img.shields.io/badge/Apple_silicon_%2B_Intel-universal-blue
[client-repo]: https://github.com/BlueBubblesApp/bluebubbles-app
[discord]: https://discord.gg/6nrGRHT
[docs]: https://docs.bluebubbles.app
[downloads]: https://bluebubbles.app/downloads
[flathub]: https://flathub.org/apps/app.bluebubbles.BlueBubbles
[guide-architecture]: CONTRIBUTING.md#8-architecture-orientation
[guide-prereqs]: CONTRIBUTING.md#1-prerequisites
[guide-running]: CONTRIBUTING.md#6-running-in-development
[guide-setup]: CONTRIBUTING.md#2-clone-and-bootstrap
[guide-test-data]: CONTRIBUTING.md#test-data-never-real-addresses
[guide-testing]: CONTRIBUTING.md#7-testing
[issues]: https://github.com/BlueBubblesApp/bluebubbles-server/issues
[msstore]: https://www.microsoft.com/store/productId/9P3XF8KJ0LSM
[play]: https://play.google.com/store/apps/details?id=com.bluebubbles.messaging
[reddit]: https://www.reddit.com/r/BlueBubbles/
[releases]: https://github.com/BlueBubblesApp/bluebubbles-server/releases/latest
[snap]: https://snapcraft.io/bluebubbles
[sponsors]: https://github.com/sponsors/BlueBubblesApp
[website]: https://bluebubbles.app
