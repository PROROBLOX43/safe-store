--[[
	SafeStore tests. Uses the built-in in-memory store, so no API access is needed.
	Run on the server (Studio: Play → Server, or the command bar) with the
	SafeStore ModuleScript in ServerScriptService.
	Prints "SafeStore: N passed, 0 failed".
]]

local SafeStore = require(game:GetService("ServerScriptService"):WaitForChild("SafeStore"))

local passed, failed = 0, 0
local function test(name: string, fn: () -> ())
	local ok, err = pcall(fn)
	if ok then
		passed += 1
	else
		failed += 1
		warn("FAIL " .. name .. ": " .. tostring(err))
	end
end

local nextId = 1000
local function fakePlayer()
	nextId += 1
	local kicked = nil
	local p = { UserId = nextId, Parent = game, Name = "Tester" .. nextId }
	function p.Kick(_self, msg)
		kicked = msg
		p.Parent = nil
	end
	function p.wasKicked()
		return kicked
	end
	return p :: any
end

local TEMPLATE = { Coins = 0, Inventory = {}, Settings = { Music = true } }

local function newStore(extra: { [string]: any }?)
	local mem = SafeStore.MemoryStore.new()
	local opts = { dataStore = mem, retries = 1, lockWaitTime = 0.5, autosaveInterval = 3600 }
	for k, v in extra or {} do
		opts[k] = v
	end
	return SafeStore.new("Test", TEMPLATE, opts), mem
end

test("new player gets a copy of the template", function()
	local store = newStore()
	local profile = store:load(fakePlayer())
	assert(profile and profile.Data.Coins == 0)
	profile.Data.Settings.Music = false
	assert(TEMPLATE.Settings.Music == true, "template must not be mutated")
end)

test("save, release and load again keeps data and unlocks", function()
	local store, mem = newStore()
	local player = fakePlayer()
	local profile = store:load(player)
	profile.Data.Coins = 250
	table.insert(profile.Data.Inventory, "Sword")
	assert(profile:release() == true)
	assert(mem._data[profile.Key].meta.lockedBy == nil, "lock cleared on release")
	assert(store:get(player) == nil)

	local again = store:load(player)
	assert(again.Data.Coins == 250 and again.Data.Inventory[1] == "Sword")
end)

test("load twice returns the same profile", function()
	local store = newStore()
	local player = fakePlayer()
	assert(store:load(player) == store:load(player))
end)

test("reconcile adds new template keys without overwriting", function()
	local data = { Coins = 5, Settings = {} }
	SafeStore._reconcile(data, { Coins = 0, Gems = 3, Settings = { Music = true }, Inventory = {} })
	assert(data.Coins == 5 and data.Gems == 3 and data.Settings.Music == true and type(data.Inventory) == "table")
end)

test("waits for another server's lock, then takes it", function()
	local store, mem = newStore()
	local player = fakePlayer()
	local key = "Player_" .. player.UserId
	mem._data[key] = { data = { Coins = 7 }, meta = { lockedBy = "other-server", lockedAt = os.time(), version = 3 } }
	local t0 = os.clock()
	local profile = store:load(player)
	assert(profile and profile.Data.Coins == 7)
	assert(os.clock() - t0 >= 0.5, "should have waited lockWaitTime")
	assert(mem._data[key].meta.lockedBy == SafeStore.SessionId)
	assert(mem._data[key].meta.version == 4)
end)

test("stale lock is taken immediately", function()
	local store, mem = newStore({ lockWaitTime = 60 })
	local player = fakePlayer()
	mem._data["Player_" .. player.UserId] = { data = { Coins = 1 }, meta = { lockedBy = "dead-server", lockedAt = os.time() - 10000 } }
	local t0 = os.clock()
	assert(store:load(player).Data.Coins == 1)
	assert(os.clock() - t0 < 1)
end)

test("losing the lock stops saving and kicks the player", function()
	local store, mem = newStore()
	local player = fakePlayer()
	local profile = store:load(player)
	profile.Data.Coins = 999
	mem._data[profile.Key].meta.lockedBy = "thief-server"
	mem._data[profile.Key].data.Coins = 1
	assert(profile:save() == false)
	assert(profile:IsActive() == false)
	assert(mem._data[profile.Key].data.Coins == 1, "must not overwrite the other server's data")
	assert(player.wasKicked() ~= nil)
end)

test("peek reads without locking", function()
	local store, mem = newStore()
	mem._data["Player_42"] = { data = { Coins = 42 }, meta = {} }
	assert(store:peek(42).Coins == 42)
	assert(mem._data["Player_42"].meta.lockedBy == nil)
end)

print(`SafeStore: {passed} passed, {failed} failed`)
return failed
