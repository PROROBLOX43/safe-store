--[[
	SafeStore — small, readable player-data saving for Roblox with session locking.
	https://github.com/PROROBLOX43/safe-store  ·  MIT License

	What it handles for you:
	  • Session locking: a player's data can only be open on ONE server at a time,
	    which stops the classic "join a second server fast" item-duplication trick.
	  • Retries with backoff and request-budget waiting, so Roblox throttling
	    doesn't lose saves.
	  • Autosave, save on leave, and save-everything on server shutdown.
	  • Template reconciling: new keys you add to the template appear in old saves.
	  • Works in Studio without API access (falls back to temporary in-memory data).

	Usage (Script in ServerScriptService):
		local SafeStore = require(game.ServerScriptService.SafeStore)
		local store = SafeStore.new("PlayerData_v1", { Coins = 0, Inventory = {} })

		game.Players.PlayerAdded:Connect(function(player)
			local profile = store:load(player)   -- yields; nil if loading failed
			if not profile then return end
			profile.Data.Coins += 100              -- just edit Data, it saves itself
		end)
]]

local DataStoreService = game:GetService("DataStoreService")
local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")

export type Options = {
	autosaveInterval: number?, -- seconds between autosaves (default 120)
	lockWaitTime: number?, -- how long to wait for another server to release a lock before taking it (default 20)
	staleLockTime: number?, -- a lock not refreshed for this long is treated as dead (default 600)
	retries: number?, -- attempts per DataStore call (default 5)
	kickOnFail: boolean?, -- kick the player if their data can't load (default true)
	kickMessage: string?,
	keyPrefix: string?, -- key = keyPrefix .. userId (default "Player_")
	dataStore: any?, -- inject a custom/mock store (anything with UpdateAsync/GetAsync)
}

export type Profile = {
	Data: { [string]: any },
	Player: Player?,
	Key: string,
	IsActive: (self: Profile) -> boolean,
	save: (self: Profile) -> boolean,
	release: (self: Profile) -> boolean,
}

local SafeStore = {}
SafeStore.__index = SafeStore

local SESSION_ID = if game.JobId ~= "" then game.JobId else "studio-" .. HttpService:GenerateGUID(false)
SafeStore.SessionId = SESSION_ID

---------------------------------------------------------------- helpers

local function deepCopy<T>(value: T): T
	if type(value) ~= "table" then
		return value
	end
	local copy = {}
	for k, v in value :: any do
		copy[deepCopy(k)] = deepCopy(v)
	end
	return copy :: any
end

-- Adds keys that exist in the template but not in the data. Never overwrites.
local function reconcile(data: { [any]: any }, template: { [any]: any })
	for key, value in template do
		if data[key] == nil then
			data[key] = deepCopy(value)
		elseif type(data[key]) == "table" and type(value) == "table" and next(value) ~= nil and #value == 0 then
			-- only recurse into dictionaries, never into arrays like Inventory
			reconcile(data[key], value)
		end
	end
end

SafeStore._deepCopy = deepCopy
SafeStore._reconcile = reconcile

local function waitForBudget(requestType: Enum.DataStoreRequestType)
	if RunService:IsStudio() then
		return
	end
	local waited = 0
	while DataStoreService:GetRequestBudgetForRequestType(requestType) < 1 and waited < 30 do
		waited += task.wait(0.5)
	end
end

-- Calls fn with retries and exponential backoff. Returns ok, result.
local function retry(attempts: number, label: string, fn: () -> any): (boolean, any)
	local lastErr
	for attempt = 1, attempts do
		local ok, result = pcall(fn)
		if ok then
			return true, result
		end
		lastErr = result
		if string.find(tostring(result), "Studio access to APIs", 1, true) then
			break -- retrying will never help
		end
		if attempt < attempts then
			task.wait(math.min(2 ^ (attempt - 1), 8))
		end
	end
	warn(`[SafeStore] {label} failed: {lastErr}`)
	return false, lastErr
end

---------------------------------------------------------------- in-memory store (Studio without API access, and tests)

local MemoryStore = {}
MemoryStore.__index = MemoryStore

function MemoryStore.new()
	return setmetatable({ _data = {} }, MemoryStore)
end

function MemoryStore:GetAsync(key: string)
	return deepCopy(self._data[key])
end

function MemoryStore:UpdateAsync(key: string, transform: (any) -> any)
	local result = transform(deepCopy(self._data[key]))
	if result ~= nil then
		self._data[key] = deepCopy(result)
	end
	return deepCopy(result)
end

SafeStore.MemoryStore = MemoryStore

---------------------------------------------------------------- profile

local Profile = {}
Profile.__index = Profile

function Profile:IsActive(): boolean
	return self._active
end

-- Writes Data. If `releasing`, the lock is cleared so the next server can load instantly.
function Profile:_write(releasing: boolean): boolean
	if not self._active then
		return false
	end
	local store = self._store
	local lostLock = false
	waitForBudget(Enum.DataStoreRequestType.UpdateAsync)
	local ok = retry(store._options.retries, "save " .. self.Key, function()
		return store._dataStore:UpdateAsync(self.Key, function(old)
			lostLock = false
			if old and old.meta and old.meta.lockedBy and old.meta.lockedBy ~= SESSION_ID then
				lostLock = true
				return nil -- another server owns this data now; don't overwrite it
			end
			local version = (old and old.meta and old.meta.version or 0) + 1
			return {
				data = self.Data,
				meta = {
					lockedBy = if releasing then nil else SESSION_ID,
					lockedAt = os.time(),
					version = version,
				},
			}
		end)
	end)
	if lostLock then
		warn(`[SafeStore] {self.Key}: session lock was taken by another server; this copy is now read-only`)
		self:_deactivate()
		local player = self.Player
		if player and player.Parent then
			player:Kick("Your data was opened on another server. Please rejoin.")
		end
		return false
	end
	return ok
end

function Profile:save(): boolean
	return self:_write(false)
end

-- Final save + unlock. Called automatically when the player leaves.
function Profile:release(): boolean
	if not self._active then
		return false
	end
	local ok = self:_write(true)
	self:_deactivate()
	return ok
end

function Profile:_deactivate()
	self._active = false
	local store = self._store
	if store._profiles[self.Key] == self then
		store._profiles[self.Key] = nil
	end
end

---------------------------------------------------------------- store

function SafeStore.new(name: string, template: { [string]: any }, options: Options?)
	assert(RunService:IsServer(), "SafeStore only runs on the server")
	assert(type(name) == "string", "SafeStore.new: name must be a string")
	assert(type(template) == "table", "SafeStore.new: template must be a table")
	local opts = options or {}
	local self = setmetatable({}, SafeStore)
	self.Name = name
	self.Template = deepCopy(template)
	self._options = {
		autosaveInterval = opts.autosaveInterval or 120,
		lockWaitTime = opts.lockWaitTime or 20,
		staleLockTime = opts.staleLockTime or 600,
		retries = opts.retries or 5,
		kickOnFail = if opts.kickOnFail == nil then true else opts.kickOnFail,
		kickMessage = opts.kickMessage or "Your data couldn't be loaded. Please rejoin in a minute.",
		keyPrefix = opts.keyPrefix or "Player_",
	}
	self._profiles = {} :: { [string]: any }
	self._loading = {} :: { [string]: boolean }
	self._isMemory = false

	if opts.dataStore then
		self._dataStore = opts.dataStore
		self._isMemory = getmetatable(opts.dataStore) == MemoryStore
	else
		local ok, ds = pcall(function()
			return DataStoreService:GetDataStore(name)
		end)
		if ok then
			self._dataStore = ds
		else
			warn(`[SafeStore] Using temporary in-memory data for "{name}" ({ds}). Nothing will be saved.`)
			self._dataStore = MemoryStore.new()
			self._isMemory = true
		end
	end

	Players.PlayerRemoving:Connect(function(player)
		local profile = self:get(player)
		if profile then
			profile:release()
		end
	end)

	game:BindToClose(function()
		self:releaseAll()
	end)

	task.spawn(function()
		while true do
			task.wait(self._options.autosaveInterval)
			local list = {}
			for _, profile in self._profiles do
				table.insert(list, profile)
			end
			-- spread saves over a few seconds instead of a burst
			local gap = if #list > 0 then math.min(1, 10 / #list) else 0
			for _, profile in list do
				if profile:IsActive() then
					task.spawn(profile.save, profile)
					task.wait(gap)
				end
			end
		end
	end)

	return self
end

function SafeStore:_keyFor(player: Player | number): string
	local userId = if type(player) == "number" then player else player.UserId
	return self._options.keyPrefix .. tostring(userId)
end

function SafeStore:_switchToMemory(reason: string)
	if self._isMemory then
		return
	end
	warn(`[SafeStore] {reason} — switching "{self.Name}" to temporary in-memory data. Enable "Studio Access to API Services" in Game Settings > Security to test real saving.`)
	self._dataStore = MemoryStore.new()
	self._isMemory = true
end

-- Tries to take the session lock. Returns "ok", data | "locked" | "error".
function SafeStore:_tryLock(key: string, force: boolean): (string, any)
	local status = "error"
	local loaded
	waitForBudget(Enum.DataStoreRequestType.UpdateAsync)
	local ok, err = retry(self._options.retries, "load " .. key, function()
		return self._dataStore:UpdateAsync(key, function(old)
			status, loaded = "error", nil
			local meta = old and old.meta
			if meta and meta.lockedBy and meta.lockedBy ~= SESSION_ID and not force then
				local age = os.time() - (meta.lockedAt or 0)
				if age < self._options.staleLockTime then
					status = "locked"
					return nil -- cancel the write, someone else has it open
				end
			end
			local data = if old and type(old.data) == "table" then old.data else deepCopy(self.Template)
			status, loaded = "ok", data
			return {
				data = data,
				meta = {
					lockedBy = SESSION_ID,
					lockedAt = os.time(),
					version = (meta and meta.version or 0) + 1,
				},
			}
		end)
	end)
	if not ok then
		if RunService:IsStudio() and string.find(tostring(err), "Studio access to APIs", 1, true) then
			self:_switchToMemory("Studio API access is off")
			return self:_tryLock(key, force)
		end
		return "error", nil
	end
	return status, loaded
end

--[[
	Loads (and locks) a player's data. Yields. Returns the profile, or nil if it
	couldn't load or the player left while loading. Calling it twice for the same
	player returns the same profile.
]]
function SafeStore:load(player: Player): Profile?
	local key = self:_keyFor(player)
	if self._profiles[key] then
		return self._profiles[key]
	end
	while self._loading[key] do
		task.wait(0.1)
	end
	if self._profiles[key] then
		return self._profiles[key]
	end
	self._loading[key] = true

	local started = os.clock()
	local status, data
	repeat
		local force = os.clock() - started >= self._options.lockWaitTime
		status, data = self:_tryLock(key, force)
		if status == "locked" then
			task.wait(3) -- the other server is usually mid-release (e.g. teleport); give it a moment
		end
	until status ~= "locked" or not player.Parent

	self._loading[key] = nil

	if status ~= "ok" then
		if self._options.kickOnFail and player.Parent then
			player:Kick(self._options.kickMessage)
		end
		return nil
	end

	reconcile(data, self.Template)
	local profile = setmetatable({
		Data = data,
		Player = player,
		Key = key,
		_store = self,
		_active = true,
	}, Profile)
	self._profiles[key] = profile

	if not player.Parent then
		-- left while we were loading: unlock straight away
		profile:release()
		return nil
	end
	return profile :: any
end

-- The loaded profile for a player, or nil (does not yield).
function SafeStore:get(player: Player): Profile?
	return self._profiles[self:_keyFor(player)]
end

-- Waits until the player's profile is loaded (or timeout seconds pass).
function SafeStore:wait(player: Player, timeout: number?): Profile?
	local limit = os.clock() + (timeout or 30)
	repeat
		local profile = self:get(player)
		if profile then
			return profile
		end
		task.wait(0.1)
	until os.clock() > limit or not player.Parent
	return nil
end

-- Reads saved data for any user id without locking it (e.g. for leaderboards or admin tools).
function SafeStore:peek(userId: number): { [string]: any }?
	local key = self:_keyFor(userId)
	local loaded = self._profiles[key]
	if loaded then
		return deepCopy(loaded.Data)
	end
	waitForBudget(Enum.DataStoreRequestType.GetAsync)
	local ok, stored = retry(self._options.retries, "peek " .. key, function()
		return self._dataStore:GetAsync(key)
	end)
	if ok and type(stored) == "table" and type(stored.data) == "table" then
		return stored.data
	end
	return nil
end

-- Saves and unlocks every loaded profile in parallel. Used on server shutdown.
function SafeStore:releaseAll()
	local pending = 0
	for _, profile in self._profiles do
		pending += 1
		task.spawn(function()
			profile:release()
			pending -= 1
		end)
	end
	local deadline = os.clock() + 25
	while pending > 0 and os.clock() < deadline do
		task.wait(0.1)
	end
end

return SafeStore
