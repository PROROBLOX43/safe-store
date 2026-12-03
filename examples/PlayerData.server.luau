-- Script in ServerScriptService. Saves coins + inventory and shows coins on the leaderboard.
local Players = game:GetService("Players")
local SafeStore = require(game:GetService("ServerScriptService"):WaitForChild("SafeStore"))

local store = SafeStore.new("PlayerData_v1", {
	Coins = 0,
	Inventory = {},
	Settings = { Music = true },
}, {
	autosaveInterval = 120,
})

local function onPlayerAdded(player: Player)
	local profile = store:load(player)
	if not profile then
		return -- failed to load: SafeStore already kicked them with a friendly message
	end

	local leaderstats = Instance.new("Folder")
	leaderstats.Name = "leaderstats"
	local coins = Instance.new("IntValue")
	coins.Name = "Coins"
	coins.Value = profile.Data.Coins
	coins.Parent = leaderstats
	leaderstats.Parent = player

	-- Give 10 coins a minute while they play.
	while profile:IsActive() do
		task.wait(60)
		if not profile:IsActive() then
			break
		end
		profile.Data.Coins += 10
		coins.Value = profile.Data.Coins
	end
end

Players.PlayerAdded:Connect(onPlayerAdded)
for _, player in Players:GetPlayers() do
	task.spawn(onPlayerAdded, player)
end

-- Other scripts can get a player's data with store:get(player) or store:wait(player).
-- Put `store` in a shared ModuleScript if several scripts need it.
