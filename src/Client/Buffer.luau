--!strict
--!native
--!optimize 2
-- Smart buffer: one per source (each client-owned entity; each server-owned kind).
-- On every packet that extends a source's stream with motion we record a need:
-- how far behind "now" the render clock must run for the sample to still be
-- ahead of it (see Receive for how it is measured). The target delay is a high quantile (Config.NeedQuantile) of the
-- last 128 needs + a margin, counting only those of the last Config.NeedWindow seconds (but always the newest
-- NEED_KEEP): an entity that barely moves adds few needs, and one old lag spike must not hold it back for minutes.
-- The target is clamped to [kind.buffer, Config.MaxBuffer]. The applied delay eases toward
-- the target (render clock runs 0.75x..1.1x) and only snaps for large changes.

local Shared = script.Parent.Parent.Shared
local Config = require(Shared.Config)

export type Source = {
	needs: { number },
	times: { number }, -- when each need was measured
	count: number, -- valid entries (<= SIZE)
	head: number, -- next write position (1-based)
	minBuffer: number,
	delay: number,
	target: number,
	dirty: boolean,
	started: boolean,
	shared: boolean, -- one source for all server-owned entities of a kind
}

local Buffer = {}

local SIZE = 128
local NEED_KEEP = 16
local top = table.create(SIZE, 0) -- scratch for top-k selection

function Buffer.new(minBuffer: number, shared: boolean?): Source
	return {
		needs = table.create(SIZE, 0),
		times = table.create(SIZE, 0),
		count = 0,
		head = 1,
		minBuffer = minBuffer,
		delay = minBuffer,
		target = minBuffer,
		dirty = false,
		started = false,
		shared = shared == true,
	}
end

function Buffer.addNeed(src: Source, need: number, at: number?)
	if need ~= need then
		return
	end
	local head = src.head
	src.needs[head] = need
	src.times[head] = at or 0
	head += 1
	if head > SIZE then
		head = 1
	end
	src.head = head
	if src.count < SIZE then
		src.count += 1
	end
	src.dirty = true
end

-- k-th largest of the needs that still count, k = ceil((1 - quantile) * count): the p95 by default.
local function pick(src: Source): number
	local newest = (src.head - 2) % SIZE
	local times, needs = src.times, src.needs
	local since = times[newest + 1] - Config.NeedWindow
	local count = src.count
	for i = NEED_KEEP, count - 1 do
		if times[(newest - i) % SIZE + 1] < since then
			count = i
			break
		end
	end
	local k = math.max(1, math.ceil(count * (1 - Config.NeedQuantile) - 1e-9))
	local filled = 0
	for i = 0, count - 1 do
		local v = needs[(newest - i) % SIZE + 1]
		if filled < k then
			-- insert keeping top[] descending
			filled += 1
			local j = filled
			while j > 1 and top[j - 1] < v do
				top[j] = top[j - 1]
				j -= 1
			end
			top[j] = v
		elseif v > top[k] then
			local j = k
			while j > 1 and top[j - 1] < v do
				top[j] = top[j - 1]
				j -= 1
			end
			top[j] = v
		end
	end
	return top[k]
end
Buffer.pick = pick

local function computeTarget(src: Source): number
	local target
	if src.count == 0 then
		target = src.minBuffer + 0.05
	else
		target = pick(src) + Config.BufferMargin
	end
	if target < src.minBuffer then
		target = src.minBuffer
	end
	local maxBuffer = Config.MaxBuffer
	if target > maxBuffer then
		target = maxBuffer
	end
	return target
end

-- Advances the applied delay toward the target. Called once per render frame.
function Buffer.update(src: Source, dt: number)
	if src.dirty then
		src.dirty = false
		src.target = computeTarget(src)
	end
	local target = src.target
	if not src.started then
		if src.count == 0 then
			src.delay = computeTarget(src)
			return
		end
		src.started = true
		src.delay = target
		return
	end
	local delay = src.delay
	local diff = target - delay
	if diff > Config.DelaySnap or diff < -Config.DelaySnap or (diff < 1e-4 and diff > -1e-4) then
		src.delay = target
		return
	end
	local step = diff * math.min(1, 5 * dt)
	local up = 0.25 * dt
	local down = -0.1 * dt
	if step > up then
		step = up
	elseif step < down then
		step = down
	end
	src.delay = delay + step
end

return Buffer
