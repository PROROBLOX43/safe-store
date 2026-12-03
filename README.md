# SafeStore

**Player data saving for Roblox that doesn't lose data or let people dupe items — in one readable ModuleScript (~400 lines).**

Most Roblox data-loss and duplication bugs come from the same few mistakes: no session lock, no retries, no save on shutdown. SafeStore does all of that for you, with an API you can learn in two minutes. It's built for people who find ProfileService/ProfileStore too much to read but still want their saving done right.

```lua
local SafeStore = require(game.ServerScriptService.SafeStore)
local store = SafeStore.new("PlayerData_v1", { Coins = 0, Inventory = {} })

game.Players.PlayerAdded:Connect(function(player)
	local profile = store:load(player)   -- yields; nil if it couldn't load
	if not profile then return end
	profile.Data.Coins += 100              -- just change Data. Saving is automatic.
end)
```

## What it does for you

| Problem | What SafeStore does |
|---|---|
| **Item duplication** — trade, then quickly join another server before the first one saved | **Session lock**: data is open on one server at a time. The second server waits for the first to release, and only takes over a lock if the first server stops responding |
| Roblox throttling / outages | Every call retries with backoff (1s, 2s, 4s, 8s) and waits for request budget |
| Data lost when a server shuts down | `BindToClose` saves and unlocks everyone in parallel |
| Data lost on crash | Autosave every 2 minutes (configurable) |
| You add `Gems = 0` to your template later | Old saves get the new key automatically (never overwrites existing values) |
| Studio has no API access | Falls back to temporary in-memory data with a warning instead of erroring |
| A server with a stale copy tries to save over newer data | Saves check the lock first; a server that lost the lock stops saving and kicks the player |

## Install

Create a **ModuleScript** named `SafeStore` in `ServerScriptService` and paste in [`src/SafeStore.luau`](src/SafeStore.luau). See [`examples/PlayerData.server.luau`](examples/PlayerData.server.luau) for a full leaderstats example.

To test real saving in Studio: **Game Settings → Security → Enable Studio Access to API Services**.

## API

### `SafeStore.new(name, template, options?)`

| Option | Default | Meaning |
|---|---|---|
| `autosaveInterval` | `120` | Seconds between autosaves |
| `lockWaitTime` | `20` | Seconds to wait for another server to release a lock before taking it |
| `staleLockTime` | `600` | A lock not refreshed for this long belongs to a dead server and is taken at once |
| `retries` | `5` | Attempts per DataStore request |
| `kickOnFail` | `true` | Kick the player with `kickMessage` if their data can't load |
| `keyPrefix` | `"Player_"` | Key is `keyPrefix .. UserId` |
| `dataStore` | — | Inject your own store, e.g. `SafeStore.MemoryStore.new()` for tests |

### Store methods

| Method | Yields | Description |
|---|---|---|
| `store:load(player)` | yes | Load and lock; returns the profile or `nil` |
| `store:get(player)` | no | The loaded profile or `nil` |
| `store:wait(player, timeout?)` | yes | Wait until loaded |
| `store:peek(userId)` | yes | Read anyone's saved data without locking (leaderboards, admin panels) |
| `store:releaseAll()` | yes | Save + unlock everything (done for you on shutdown) |

### Profile

| Member | Description |
|---|---|
| `profile.Data` | The player's data table. Edit it directly |
| `profile:save()` | Save now (e.g. right after a Robux purchase) |
| `profile:release()` | Final save + unlock (done for you when the player leaves) |
| `profile:IsActive()` | `false` once released or if the lock was lost |

## Saved format

```lua
{ data = { ...your data... }, meta = { lockedBy = "<JobId>", lockedAt = 1733200000, version = 12 } }
```

Coming from plain `SetAsync(userId, data)` saves? Use a new store name (e.g. `PlayerData_v2`) and copy old data across in a one-off migration — SafeStore won't read the old flat format.

## Tips

- Save right after anything that costs Robux: `profile:save()` inside `ProcessReceipt`.
- Keep data JSON-friendly: no Instances, no mixed array/dictionary tables, no NaN.
- One store per kind of data. Most games need exactly one.

## Tests

[`tests/SafeStore.spec.luau`](tests/SafeStore.spec.luau) covers loading, release, re-load, reconciling, waiting for and taking another server's lock, stale locks, lost locks and peeking. It uses the in-memory store, so it runs with API access off: put SafeStore in ServerScriptService and run the spec on the server.

## License

MIT © QuartzGamesStudios
