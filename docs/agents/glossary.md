# Glossary

The words these documents use in a sense of their own. A word with an ordinary meaning is not
here; a word used two ways says which way each document means.

| Word | Means |
|---|---|
| **the reference**, **Node** | The Electron/Node.js server this one replaces. Its v1 wire is the contract (`AGENTS.md` rule 1); nothing else about it is |
| **the wire** | What a client can observe: routes, status codes, envelope keys, `error.type`, payload shapes, socket events |
| **v1**, **v2** | `/api/v1` is the reference's route table, frozen in its fields. `/api/v2` is this server's own surface and changes freely. A route the reference lacks lives in an `AdditiveRoutes+<Family>.swift` file |
| **door** | The one sanctioned way to do something. "X has one door" means any other path to X is a bug, and usually a failing test. `MessagesDoor` is the door to Messages specifically (`Sources/BBInterfaces/AGENTS.md`); `withTimeout` and its siblings are the doors for waiting (`docs/agents/performance.md`); the app's facades are its doors to the server |
| **facade** | A group of the app's accessors to the running server, such as `model.messaging` or `model.security`, declared in `ServerAccess.swift` and built only by `AppModel` |
| **follow** | Observe a live value through an async stream, from a child model's `OwnedTask`, rather than polling it. "Live state is followed, never polled" (`Sources/BlueBubblesApp/AGENTS.md`) |
| **glance** | A value shown for orientation, not as the content of a page: Home's count tiles. A failed read of a glance may show a placeholder instead of an error, which is the one place `try?` needs no comment saying where the failure goes. `Glance` is also the Home model type that holds them |
| **operator** | The person using the app. A change the app makes runs inside `asOperator` so the audit log names them; the other actors are a client (inside a request) and the system (a service acting on its own) |
| **host value** | The struct a service declares as its `typealias Host`: exactly the capabilities that one service uses, such as `MCPServiceHost`. A service never takes the whole `AppContext` |
| **lane** | A service's serial chain of tasks in the registry: every start, stop, restart and retry for that service waits for the one before it (`docs/agents/architecture.md`) |
| **helper** | The dylib injected into Messages.app (or FaceTime.app) that calls the Private API. Built for the slice that app runs, `arm64e` on Apple Silicon (`Helper/AGENTS.md`) |
| **version ladder** | A list of selectors or initializers for one call, newest first, of which each macOS release answers exactly one. Read through `IMCoreRuntime` (`Helper/AGENTS.md`) |
| **observation ladder**, **rung** | How the helper learns of an inbound event, in four rungs from a posted notification (1) to swizzling a UI method (4). Each event sits on the highest rung that works (`docs/OBSERVATION_LADDER.md`). "Rung" alone means this one |
| **ledger**, **ceiling**, **budget** | A count the build holds a list of exceptions to, failing when the list grows past it (`docs/TESTING.md`, "The exception budget") |
| **plan** | A document describing what will be built. It carries a **Status:** line and becomes reference once built (`docs/WRITING.md`) |
