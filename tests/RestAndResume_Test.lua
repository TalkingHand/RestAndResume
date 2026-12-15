-- Rest and Resume in-game test (pzt TEST_FILES only, not shipped). One client, every scenario.
-- Driver: RARTest.start() starts a coroutine on OnTick; RARTest.poll() re-queues itself (PZTest.step)
-- until all scenarios ended. Results: "[RARTest] PASS/FAIL" lines; failures also "[PZTest] FAIL".
-- Endurance is set directly to reach the stop thresholds quickly; one check uses real sitting regen.

RARTest = RARTest or {}
local T = RARTest
local R = function() return RestAndResume end

local function log(...)
	local parts = {}
	for i = 1, select("#", ...) do parts[#parts + 1] = tostring(select(i, ...)) end
	print("[RARTest] " .. table.concat(parts, " "))
end

T.pass, T.fail = 0, 0
local function check(ok, label, extra)
	if ok then T.pass = T.pass + 1 else T.fail = T.fail + 1 end
	log(ok and "PASS" or "FAIL", T.scenario or "", label, extra ~= nil and tostring(extra) or "")
	if not ok and PZTest and PZTest.fail then PZTest.fail("RARTest " .. tostring(T.scenario) .. " " .. label .. " " .. tostring(extra or "")) end
	return ok
end

local function p() return getPlayer() end
local function stats() return p():getStats() end
local function setEnd(v) stats():set(CharacterStat.ENDURANCE, v) end
local function getEnd() return stats():get(CharacterStat.ENDURANCE) end
local function moodle(t) return p():getMoodles():getMoodleLevel(t) end
local function queue() return ISTimedActionQueue.getTimedActionQueue(p()).queue end
local function current() return queue()[1] end
local function state() return R().states[p():getPlayerNum()] end

-- character state for timeouts: why could nothing start?
function T.diag(label)
	local pl = p()
	local parts = {}
	local function add(k, f) local ok, v = pcall(f); parts[#parts + 1] = k .. "=" .. (ok and tostring(v) or "?") end
	add("ctx", function() return pl:getCurrentActionContextStateName() end)
	add("state", function() local st = pl:getCurrentState(); return st and tostring(st):match("([%w_]+)@") or tostring(st) end)
	add("sitting", function() return pl:isSitting() end)
	add("sitGround", function() return pl:isSitOnGround() end)
	add("exStarted", function() return pl:getVariableBoolean("ExerciseStarted") end)
	add("exEnded", function() return pl:getVariableBoolean("ExerciseEnded") end)
	add("fitFinished", function() return pl:getVariableString("FitnessFinished") end)
	add("curExe", function() return pl:getFitness():getCurrentExe() end)
	add("javaActions", function() return pl:getCharacterActions():size() end)
	add("queue", function()
		local t = {}
		for _, a in ipairs(queue()) do t[#t + 1] = tostring(a.Type) .. (a:isStarted() and "*" or "") end
		return table.concat(t, ",")
	end)
	add("pos", function() return math.floor(pl:getX()) .. "," .. math.floor(pl:getY()) .. "," .. math.floor(pl:getZ()) end)
	add("endurance", function() return string.format("%.2f", getEnd()) end)
	log("DIAG", label, table.concat(parts, " "))
end

------------------------------------------------------------------ coroutine helpers
local function yield() coroutine.yield() end
local function waitTicks(n) for _ = 1, n do yield() end end
local function waitUntil(fn, ticks, label)
	for i = 1, ticks do
		local ok, res = pcall(fn)
		if ok and res then return true, i end
		yield()
	end
	if label then log("timeout:", label, ticks); T.diag(label) end
	return false
end

local function protect()
	local pl = p()
	pl:setInvisible(true)
	pl:setZombiesDontAttack(true)
	local list = getCell():getZombieList()
	for i = list:size() - 1, 0, -1 do
		local z = list:get(i)
		if z and z:DistTo(pl) < 60 then z:removeFromSquare(); z:removeFromWorld() end
	end
end

local function clearSquare(sq)
	if not sq then return end
	local objs = sq:getObjects()
	for i = objs:size() - 1, 1, -1 do
		local o = objs:get(i)
		if o and o ~= sq:getFloor() then sq:transmitRemoveItemFromSquare(o) end
	end
	sq:RecalcProperties()
end

local function addTree(x, y, z)
	local sq = getCell():getGridSquare(x, y, z)
	clearSquare(sq)
	local tree = IsoTree.new(sq, "e_americanholly_1_3")
	sq:AddTileObject(tree)
	sq:RecalcProperties()
	T.home[tree] = { x = x, y = y, z = z }
	return tree
end

-- A felled tree's IsoTree goes back to a pool (IsoTree.toppleTree -> ObjectCache.push) and
-- CellLoader.DoTileObjectCreation hands it out (IsoTree.getNew) for trees of newly loaded chunks:
-- a held reference can turn into another tree elsewhere (run 5: "tree2 idx=1 hp=80 sq=11122,6696"
-- after AreaTasks had felled it). So trees are checked at the square they were put on.
T.home = T.home or {}
local function homeSquare(tree)
	local h = tree and T.home[tree]
	return h and getCell():getGridSquare(h.x, h.y, h.z) or nil
end
-- the tree object if it still stands on its own square, else nil
local function treeAt(tree)
	local sq = homeSquare(tree)
	local t = sq and sq:getTree()
	if t and t == tree and t:getObjectIndex() >= 0 then return t end
	return nil
end
-- any tree standing on the square this one was put on
local function squareHasTree(tree)
	local sq = homeSquare(tree)
	return sq ~= nil and sq:getTree() ~= nil
end

local function removeTree(tree)
	local t = treeAt(tree)
	if t then t:getSquare():transmitRemoveItemFromSquare(t) end
end

local function giveAxe()
	local pl = p()
	local inv = pl:getInventory()
	local axe = inv:getFirstTypeRecurse("Base.Axe") or inv:AddItem("Base.Axe")
	pl:setPrimaryHandItem(axe)
	pl:setSecondaryHandItem(axe)
	return axe
end

local function standUp()
	local pl = p()
	if pl:isSitting() then pl:setVariable("forceGetUp", true) end
	waitUntil(function() return not p():isSitting() end, 600, "stand up")
	waitTicks(30)
end

-- fresh start for a scenario: nothing queued, no rest state, fed, rested, standing
local function reset(name)
	T.scenario = name
	log("---- scenario", name)
	T.diag("before reset")
	local pl = p()
	-- a scenario that left the character in the exercise state makes every later one time out
	local okCtx, ctx = pcall(function() return pl:getCurrentActionContextStateName() end)
	if okCtx and ctx == "fitness" then
		check(false, "previous scenario left the character in FitnessState (recovering)")
		pl:setVariable("ExerciseStarted", false)
		pl:setVariable("ExerciseEnded", true)
		pl:SetVariable("FitnessFinished", "true")
		pcall(function() pl:getFitness():setCurrentExercise(nil) end)
		for _ = 1, 300 do
			if pl:getCurrentActionContextStateName() ~= "fitness" then break end
			yield()
		end
		T.diag("after fitness recovery")
	end
	protect()
	ISTimedActionQueue.clear(pl)
	pl:StopAllActionQueue()
	R().states = {}
	R().counts = {}
	-- time-up continuation off by default: only scenario 10 turns it on (older scenarios end exercise by time)
	R().overrides = { moodleLimit = 3, enabled = true, continueOnTimeUp = false }
	R().loopCounts = {}
	local s = stats()
	s:set(CharacterStat.HUNGER, 0)
	s:set(CharacterStat.THIRST, 0)
	s:set(CharacterStat.FATIGUE, 0)
	pl:getBodyDamage():RestoreToFullHealth()
	setEnd(1.0)
	waitTicks(10)
	standUp()
	ISTimedActionQueue.clear(pl)
	waitTicks(30)
	T.diag("after reset")
end

local function base()
	local pl = p()
	return math.floor(pl:getX()), math.floor(pl:getY()), math.floor(pl:getZ())
end

local function waitResting(label)
	local ok = waitUntil(function() local st = state(); return st and st.phase == "resting" end, 1500, label .. " resting")
	check(ok, label .. ": sitting and resting")
	check(p():isSitOnGround(), label .. ": isSitOnGround")
	return ok
end

------------------------------------------------------------------ scenarios

-- 1. exercise with the fitness window open (vanilla OK path)
local function fitnessUI()
	reset("1 fitness (window)")
	local pl = p()
	local ui = ISFitnessUI:new(0, 0, 600, 350, pl)
	ui:initialise()
	ui:addToUIManager()
	ui.selectedExe = "squats"
	ui:selectedNewExercise()
	ui.exeTime:setText("30")
	ui:onClick({ internal = "OK" })
	local ok = waitUntil(function() local c = current(); return c and c.Type == "ISFitnessAction" and c:isStarted() end, 900, "fitness start")
	check(ok, "exercise started")
	if not ok then ui:removeFromUIManager(); ISFitnessUI.instance[pl:getPlayerNum() + 1] = nil; return end
	waitTicks(180)
	setEnd(0.2)
	ok = waitUntil(function() local st = state(); return st and st.rec.kind == "fitness" end, 600, "fitness detect")
	check(ok, "stop detected as exercise (endurance 0.2, moodle " .. moodle(MoodleType.ENDURANCE) .. ")")
	if not ok then return end
	local rec = state().rec
	check(rec.exercise == "squats", "same exercise recorded", rec.exercise)
	-- 25-30 minutes left, rounded up to the window's 10-minute step, never above the 30 chosen
	check(rec.minutes == 30, "remaining minutes on the window step", rec.minutes)
	if not waitResting("fitness") then return end
	-- real regen while sitting (no forced value): endurance must go up
	local e0 = getEnd()
	waitTicks(600)
	local e1 = getEnd()
	check(e1 > e0 + 0.005, "endurance regenerates while sitting", string.format("%.4f -> %.4f", e0, e1))
	check(state() ~= nil and state().phase == "resting", "still resting below the target")
	setEnd(0.97)
	ok = waitUntil(function() local c = current(); return state() == nil and c and c.Type == "ISFitnessAction" and c:isStarted() end, 1500, "fitness resume")
	check(ok, "same exercise started again")
	local c = current()
	if c and c.Type == "ISFitnessAction" then
		check(c.exercise == "squats", "resumed exercise type", c.exercise)
		check(c.timeToExe == rec.minutes, "resumed for the remaining minutes", tostring(c.timeToExe) .. " vs " .. tostring(rec.minutes))
	end
	check(ui.exeTime:getInternalText() == "30", "window shows the resumed minutes", ui.exeTime:getInternalText())
	local cnt = R().counts[pl:getPlayerNum()]
	check(cnt and cnt.n == 1, "repeat count 1", cnt and cnt.n)
	-- CANCEL button (vanilla: Java forceStop) must not resume
	setEnd(0.6)
	waitTicks(30)
	ui:onClick({ internal = "CANCEL" })
	waitTicks(240)
	check(state() == nil, "CANCEL button: no rest")
	ui:setVisible(false); ui:removeFromUIManager(); ISFitnessUI.instance[pl:getPlayerNum() + 1] = nil
end

-- 2. exercise without the window (our equip + queue path), dumbbell exercise
local function fitnessNoUI()
	reset("2 fitness (no window)")
	local pl = p()
	local data = FitnessExercises.exercisesType.squats
	ISTimedActionQueue.add(ISFitnessAction:new(pl, "squats", 20, data, data.type))
	local ok = waitUntil(function() local c = current(); return c and c.Type == "ISFitnessAction" and c:isStarted() end, 900, "fitness2 start")
	check(ok, "exercise started")
	if not ok then return end
	waitTicks(120)
	setEnd(0.2)
	ok = waitUntil(function() local st = state(); return st and st.rec.kind == "fitness" end, 600)
	check(ok, "stop detected")
	if not ok or not waitResting("fitness2") then return end
	setEnd(0.97)
	ok = waitUntil(function() local c = current(); return state() == nil and c and c.Type == "ISFitnessAction" and c:isStarted() end, 1500, "fitness2 resume")
	check(ok, "exercise started again without the window")
	-- let the resumed exercise really run (a stop in the same frame as the start left the
	-- character in FitnessState in run 025149)
	waitTicks(120)
	T.diag("resumed exercise running")
	-- 7c. time over: endMS in the past -> vanilla stops it, no resume
	local c = current()
	if c and c.Type == "ISFitnessAction" then
		setEnd(0.2) -- also tired, but the time is up first
		c.endMS = getGameTime():getCalender():getTimeInMillis() - 1
	end
	waitTicks(240)
	check(state() == nil, "time over: no rest even when tired")
	local idle = waitUntil(function() return p():getCurrentActionContextStateName() == "idle" end, 300, "idle after time over")
	check(idle, "back to idle after the exercise time ran out")
end

-- 3. vanilla tree chopping
local function chop()
	reset("3 vanilla chop")
	local x, y, z = base()
	local tree = addTree(x, y - 2, z)
	giveAxe()
	ISWorldObjectContextMenu.doChopTree(p(), tree)
	local ok = waitUntil(function() local c = current(); return c and c.Type == "ISChopTreeAction" and c:isStarted() end, 900, "chop start")
	check(ok, "chopping started")
	if not ok then removeTree(tree) return end
	waitTicks(300)
	local h0 = tree:getHealth()
	setEnd(0.05)
	ok = waitUntil(function() local st = state(); return st and st.rec.kind == "chop" end, 600, "chop detect")
	check(ok, "stop detected as chop (moodle " .. moodle(MoodleType.ENDURANCE) .. ")")
	if not ok then removeTree(tree) return end
	check(state().rec.x == x and state().rec.y == y - 2, "same tree square recorded")
	if not waitResting("chop") then removeTree(tree) return end
	local h1 = tree:getHealth()
	setEnd(0.97)
	ok = waitUntil(function() local c = current(); return state() == nil and c and c.Type == "ISChopTreeAction" and c:isStarted() end, 1500, "chop resume")
	check(ok, "chopping started again")
	local c = current()
	check(c and c.tree == tree, "same tree object")
	check(h1 <= h0, "tree damage kept while resting", h0 .. " -> " .. h1)
	waitTicks(400)
	local h2 = treeAt(tree) and tree:getHealth() or -1
	check(h2 < h1, "resumed chopping damages the same tree further", h1 .. " -> " .. h2)
	T.chopTree = tree
end

-- a 7x5 block north of (x, y) for the AreaTasks scenarios (rows y-6..y-2, columns x-3..x+3), moved
-- to open ground: run 074440 (combined save, player at 11201,6745) put it under a house (StructuralCollapse
-- checked the z=1 floors over it after clearSquare) and the resumed job ended "completed" with trees up
local function blockClear(bx, by, z)
	local cell = getCell()
	for yy = by - 6, by - 2 do
		for xx = bx - 3, bx + 3 do
			local sq = cell:getGridSquare(xx, yy, z)
			if not sq or sq:getBuilding() or sq:getRoom() or not sq:isOutside() then return false end
			local up = cell:getGridSquare(xx, yy, z + 1)
			if up and up:getFloor() then return false end
		end
	end
	return true
end
local function openArea()
	local x, y, z = base()
	if blockClear(x, y, z) then return x, y, z end
	for r = 2, 30, 2 do
		for dx = -r, r, 2 do
			for _, dy in ipairs({ -r, r }) do
				if blockClear(x + dx, y + dy, z) then log("open area moved by", dx, dy); return x + dx, y + dy, z end
			end
		end
		for dy = -r + 2, r - 2, 2 do
			for _, dx in ipairs({ -r, r }) do
				if blockClear(x + dx, y + dy, z) then log("open area moved by", dx, dy); return x + dx, y + dy, z end
			end
		end
	end
	log("no open area within 30 tiles - using the player's spot")
	return x, y, z
end

local function areaDiag(label, job, trees)
	local parts = {}
	if job then
		for _, k in ipairs({ "status", "completed", "unreachable", "skipped", "stale", "blockedReason" }) do
			parts[#parts + 1] = k .. "=" .. tostring(job[k])
		end
	end
	for i, t in ipairs(trees) do
		local h = T.home[t]
		local live = treeAt(t)
		parts[#parts + 1] = string.format("tree%d home=%s standing=%s hp=%s squareHasTree=%s", i,
			h and (h.x .. "," .. h.y) or "?", tostring(live ~= nil), tostring(live and live:getHealth() or "-"),
			tostring(squareHasTree(t)))
	end
	log("AREA", label, table.concat(parts, " "))
end

-- 4. AreaTasks continuous chopping: job blocked by RequiresEndurance, restarted with the same area
local function areaTasks()
	reset("4 AreaTasks chop")
	if not (AreaTasks and AreaTasks.WorkController and AreaTasks.Tasks and AreaTasks.Tasks.CutDownTree) then
		check(false, "AreaTasks loaded")
		return
	end
	removeTree(T.chopTree)
	local x, y, z = openArea()
	for yy = y - 6, y - 2 do for xx = x - 3, x + 3 do clearSquare(getCell():getGridSquare(xx, yy, z)) end end
	local trees = { addTree(x - 2, y - 4, z), addTree(x + 2, y - 4, z) }
	giveAxe()
	local bounds = AreaTasks.Core.makeBounds(x - 3, y - 5, x + 3, y - 3, z)
	local job = AreaTasks.WorkController.start(AreaTasks.Tasks.CutDownTree, p(), bounds, nil)
	check(job ~= nil, "AreaTasks job started")
	if not job then return end
	check(R().areaJobs[job] ~= nil, "start wrapper remembered the area")
	local ok = waitUntil(function() local c = current(); return c and c.Type == "ISChopTreeAction" and c:isStarted() end, 2400, "area chop start")
	check(ok, "job is chopping")
	if not ok then return end
	check(current().areaTasksObserver ~= nil, "native chop is observed by AreaTasks")
	waitTicks(200)
	setEnd(0.05)
	ok = waitUntil(function() local st = state(); return st and st.rec.kind == "areatasks" end, 600, "area detect")
	check(ok, "AreaTasks blocked(RequiresEndurance) detected")
	check(job.status == "blocked", "job ended blocked", job.status)
	check(AreaTasks.WorkController.activeByPlayer[0] == nil, "no job running while resting")
	if not ok then return end
	check(state().rec.kind == "areatasks", "not taken over by the vanilla chop adapter")
	if not waitResting("area") then return end
	setEnd(0.97)
	ok = waitUntil(function() return state() == nil and AreaTasks.WorkController.activeByPlayer[0] ~= nil end, 1500, "area resume")
	check(ok, "AreaTasks job started again")
	local job2 = AreaTasks.WorkController.activeByPlayer[0]
	if job2 then
		local info = R().areaJobs[job2]
		check(job2 ~= job and job2.task == job.task, "same task, new job")
		check(info and info.bounds.x1 == bounds.x1 and info.bounds.y2 == bounds.y2 and info.bounds.z == bounds.z, "same area")
		-- let it finish quickly
		for _, t in ipairs(trees) do local live = treeAt(t); if live then live:setHealth(1) end end
		ok = waitUntil(function() return AreaTasks.WorkController.activeByPlayer[0] == nil end, 3600, "area finish")
		areaDiag("job2 finished", job2, trees)
		check(ok and job2.status == "completed", "resumed job completed", job2.status)
		-- a felled tree can stay in the square for a few frames after the job counts it
		local down = waitUntil(function() return not squareHasTree(trees[1]) and not squareHasTree(trees[2]) end, 300)
		if not down then areaDiag("trees still up", job2, trees) end
		check(down, "both trees in the area are down")
	end
end

-- start a chop and exhaust it, wait until resting; returns the tree
local function chopToRest(label)
	local x, y, z = base()
	local tree = addTree(x, y - 2, z)
	giveAxe()
	ISWorldObjectContextMenu.doChopTree(p(), tree)
	if not waitUntil(function() local c = current(); return c and c.Type == "ISChopTreeAction" and c:isStarted() end, 900, label .. " chop") then
		check(false, label .. ": chopping started")
		return tree, false
	end
	waitTicks(60)
	setEnd(0.05)
	if not waitUntil(function() local st = state(); return st and st.rec.kind == "chop" end, 600) then
		check(false, label .. ": detected")
		return tree, false
	end
	return tree, waitResting(label)
end

-- 5. zombie near while resting
local function zombie()
	reset("5 zombie")
	local tree, ok = chopToRest("zombie")
	if ok then
		local x, y, z = base()
		R().overrides.zombieRange = 12
		-- 4 tiles: inside the "any zombie, seen or not" radius (R.CLOSE = 5); whether the seated
		-- character can see it depends on facing and light, so the seen-range rule is not tested here
		local zs = addZombiesInOutfit(x + 4, y, z, 1, nil, 50)
		log("spawned zombies", zs and zs:size())
		ok = waitUntil(function() return state() == nil end, 900, "zombie cancel")
		check(ok, "zombie within 4 tiles cancels the rest")
		waitUntil(function() return not p():isSitting() end, 600)
		check(not p():isSitting(), "character stands up")
		waitTicks(120)
		local c = current()
		check(not (c and c.Type == "ISChopTreeAction"), "chopping not resumed")
	end
	protect()
	removeTree(tree)
end

-- 6. player stands up / does something else while resting
local function playerCancel()
	reset("6a stand up")
	local tree, ok = chopToRest("standup")
	if ok then
		p():setVariable("forceGetUp", true) -- same as the vanilla sit key while sitting
		ok = waitUntil(function() return state() == nil end, 600, "standup cancel")
		check(ok, "standing up cancels the resume")
		setEnd(0.97)
		waitTicks(300)
		local c = current()
		check(not (c and c.Type == "ISChopTreeAction"), "chopping not resumed after standing up")
	end
	removeTree(tree)

	reset("6b other action")
	tree, ok = chopToRest("other")
	if ok then
		local axe = p():getPrimaryHandItem()
		ISTimedActionQueue.add(ISUnequipAction:new(p(), axe, 50))
		ok = waitUntil(function() return state() == nil end, 600, "other cancel")
		check(ok, "another action cancels the resume")
		setEnd(0.97)
		waitTicks(300)
		local c = current()
		check(not (c and c.Type == "ISChopTreeAction"), "chopping not resumed after another action")
	end
	removeTree(tree)
end

-- 7. exercise stopped while in pain (muscle soreness): no resume
local function pain()
	reset("7 pain")
	local pl = p()
	local data = FitnessExercises.exercisesType.pushups
	ISTimedActionQueue.add(ISFitnessAction:new(pl, "pushups", 20, data, data.type))
	local ok = waitUntil(function() local c = current(); return c and c.Type == "ISFitnessAction" and c:isStarted() end, 900, "pain start")
	check(ok, "exercise started")
	if not ok then return end
	local bd = pl:getBodyDamage()
	for _, part in ipairs({ BodyPartType.UpperArm_L, BodyPartType.UpperArm_R, BodyPartType.Torso_Upper, BodyPartType.ForeArm_L, BodyPartType.ForeArm_R }) do
		bd:getBodyPart(part):setAdditionalPain(100)
	end
	waitUntil(function() return moodle(MoodleType.PAIN) > 3 end, 600, "pain moodle")
	log("pain moodle", moodle(MoodleType.PAIN))
	setEnd(0.2)
	waitTicks(300)
	check(moodle(MoodleType.PAIN) > 3, "pain moodle above 3", moodle(MoodleType.PAIN))
	check(state() == nil, "tired + pain: no rest/resume")
	local c = current()
	check(not (c and c.Type == "ISFitnessAction"), "exercise not restarted")
end

-- 8. action without an adapter: rest only
RARTestAction = ISBaseTimedAction:derive("RARTestAction")
function RARTestAction:isValid() return self.character:isEnduranceSufficientForAction() end
function RARTestAction:update() end
function RARTestAction:start() end
function RARTestAction:stop() ISBaseTimedAction.stop(self) end
function RARTestAction:perform() ISBaseTimedAction.perform(self) end
function RARTestAction:new(character)
	local o = ISBaseTimedAction.new(self, character)
	o.maxTime = -1
	return o
end

local function restOnly()
	reset("8 rest only")
	ISTimedActionQueue.add(RARTestAction:new(p()))
	local ok = waitUntil(function() local c = current(); return c and c.Type == "RARTestAction" and c:isStarted() end, 300, "test action")
	check(ok, "test action running")
	setEnd(0.05)
	ok = waitUntil(function() local st = state(); return st and st.rec.kind == "rest" end, 600, "rest detect")
	check(ok, "no-adapter action: rest started")
	if not ok or not waitResting("restonly") then return end
	setEnd(0.97)
	ok = waitUntil(function() return state() == nil end, 600, "rest end")
	check(ok, "rest ended after recovery")
	waitTicks(120)
	check(current() == nil, "nothing resumed")
	check(p():isSitOnGround(), "stays seated after rest-only")

	-- option off: no rest
	reset("8b rest only off")
	R().overrides.restOnly = false
	ISTimedActionQueue.add(RARTestAction:new(p()))
	waitUntil(function() local c = current(); return c and c:isStarted() end, 300)
	setEnd(0.05)
	waitTicks(300)
	check(state() == nil, "restOnly option off: no rest")
end

-- 9. limits: repeat count and moodle level
local function limits()
	reset("9a repeat limit")
	R().overrides.maxRepeats = 1
	local tree, ok = chopToRest("limit1")
	if ok then
		setEnd(0.97)
		ok = waitUntil(function() local c = current(); return state() == nil and c and c.Type == "ISChopTreeAction" and c:isStarted() end, 1500, "limit resume")
		check(ok, "first resume happens")
		waitTicks(60)
		setEnd(0.05)
		waitTicks(400)
		check(state() == nil, "second stop: limit reached, no rest")
		check(R().counts[p():getPlayerNum()] == nil, "count cleared")
	end
	removeTree(tree)

	reset("9b moodle limit while resting")
	R().overrides.moodleLimit = 1
	tree, ok = chopToRest("moodle")
	if ok then
		stats():set(CharacterStat.THIRST, 0.9)
		ok = waitUntil(function() return state() == nil end, 900, "moodle cancel")
		check(ok, "thirst above limit cancels the rest", moodle(MoodleType.THIRST))
	end
	removeTree(tree)

	reset("9c moodle limit at stop")
	R().overrides.moodleLimit = 0
	stats():set(CharacterStat.HUNGER, 0.5)
	waitTicks(60)
	local x, y, z = base()
	tree = addTree(x, y - 2, z)
	giveAxe()
	ISWorldObjectContextMenu.doChopTree(p(), tree)
	waitUntil(function() local c = current(); return c and c.Type == "ISChopTreeAction" and c:isStarted() end, 900)
	setEnd(0.05)
	waitTicks(300)
	check(state() == nil, "hungry at stop (limit 0): no rest", moodle(MoodleType.HUNGRY))
	removeTree(tree)

	-- 9d. pain (muscle stiffness after exercise) above the moodle limit: AreaTasks chop still rests
	-- (seen in play 2026-11-10: "not resting: PAIN moodle above limit" after burpees)
	reset("9d pain does not stop the AreaTasks rest")
	R().overrides.moodleLimit = 2
	if not (AreaTasks and AreaTasks.WorkController and AreaTasks.Tasks and AreaTasks.Tasks.CutDownTree) then
		check(false, "AreaTasks loaded")
		return
	end
	local bd = p():getBodyDamage()
	for _, part in ipairs({ BodyPartType.UpperLeg_L, BodyPartType.UpperLeg_R, BodyPartType.LowerLeg_L, BodyPartType.LowerLeg_R }) do
		bd:getBodyPart(part):setAdditionalPain(100)
	end
	waitUntil(function() return moodle(MoodleType.PAIN) > 2 end, 600, "9d pain moodle")
	check(moodle(MoodleType.PAIN) > 2, "pain moodle above limit 2", moodle(MoodleType.PAIN))
	local x, y, z = openArea()
	for yy = y - 6, y - 2 do for xx = x - 3, x + 3 do clearSquare(getCell():getGridSquare(xx, yy, z)) end end
	local t9 = addTree(x, y - 4, z)
	giveAxe()
	local job = AreaTasks.WorkController.start(AreaTasks.Tasks.CutDownTree, p(), AreaTasks.Core.makeBounds(x - 3, y - 5, x + 3, y - 3, z), nil)
	ok = job ~= nil and waitUntil(function() local c = current(); return c and c.Type == "ISChopTreeAction" and c:isStarted() end, 2400, "9d chop start")
	check(ok, "9d: AreaTasks job chopping")
	if ok then
		waitTicks(120)
		setEnd(0.05)
		ok = waitUntil(function() local st = state(); return st and st.rec.kind == "areatasks" end, 600, "9d detect")
		check(ok, "in pain: AreaTasks endurance block still starts the rest", moodle(MoodleType.PAIN))
		if ok and waitResting("9d") then
			setEnd(0.97)
			ok = waitUntil(function() return state() == nil and AreaTasks.WorkController.activeByPlayer[0] ~= nil end, 1500, "9d resume")
			check(ok, "in pain: AreaTasks job started again")
		end
	end
	-- end the job the way AreaTasks does (stopRequested), so the next scenario starts clean
	local j = AreaTasks.WorkController.activeByPlayer[0]
	if j then
		j.stopRequested = true
		ISTimedActionQueue.clear(p())
		waitUntil(function() return AreaTasks.WorkController.activeByPlayer[0] == nil end, 900, "9d job end")
	end
	removeTree(t9)
end

-- 10. exercise time ran out: continue the same exercise (option continueOnTimeUp)
local function nowMS() return getGameTime():getCalender():getTimeInMillis() end
local function fitnessRunning(other)
	local c = current()
	if c and c.Type == "ISFitnessAction" and c:isStarted() and c ~= other then return c end
	return nil
end
local function fitnessQueued()
	local c = current()
	return c ~= nil and c.Type == "ISFitnessAction"
end
local function loopCount()
	local lc = R().loopCounts[p():getPlayerNum()]
	return lc and lc.n or 0
end
local function startExercise(label, exe, minutes)
	local data = FitnessExercises.exercisesType[exe]
	ISTimedActionQueue.add(ISFitnessAction:new(p(), exe, minutes, data, data.type))
	local ok = waitUntil(function() return fitnessRunning() end, 900, label .. " start")
	check(ok, label .. ": exercise started")
	if not ok then return nil end
	waitTicks(120)
	return current()
end
local function timeUp(c) c.endMS = nowMS() - 1 end

local function loopNoUI()
	reset("10a time up -> continue (no window), chain, limit")
	R().overrides.continueOnTimeUp = true
	R().overrides.maxLoops = 2
	local c = startExercise("10a", "squats", 20)
	if not c then return end
	check(c._rarChain ~= true, "player's own exercise is not a chain")
	timeUp(c)
	local ok = waitUntil(function() local st = state(); return st and st.rec.loop end, 300, "10a detect")
	check(ok, "time up detected as continue")
	if ok then
		check(state().phase == "start", "not tired: starts without resting", state().phase)
		check(state().rec.minutes == 20, "same minutes recorded", state().rec.minutes)
	end
	ok = waitUntil(function() return state() == nil and fitnessRunning(c) end, 1200, "10a continue")
	check(ok, "same exercise started again")
	local c2 = current()
	if not ok or not c2 then return end
	check(c2.exercise == "squats", "continued exercise type", c2.exercise)
	check(c2.timeToExe == 20, "continued for the first chosen time", c2.timeToExe)
	check(c2._rarChain == true, "continued exercise marked as chain")
	check(loopCount() == 1, "loop count 1", loopCount())
	check(not p():isSitOnGround(), "did not sit down")
	waitTicks(120)
	-- second time up: chained, count 2
	timeUp(c2)
	ok = waitUntil(function() return state() == nil and fitnessRunning(c2) end, 1500, "10a continue 2")
	check(ok, "continued a second time")
	check(loopCount() == 2, "loop count 2", loopCount())
	local c3 = current()
	if not ok or not c3 then return end
	waitTicks(120)
	-- third time up: limit 2 reached -> stop
	timeUp(c3)
	waitTicks(300)
	check(state() == nil, "limit reached: no continue state")
	check(not fitnessQueued(), "limit reached: exercise not started again")
	check(R().loopCounts[p():getPlayerNum()] == nil, "loop count cleared at the limit")
	local idle = waitUntil(function() return p():getCurrentActionContextStateName() == "idle" end, 300, "10a idle")
	check(idle, "back to idle after the limit")
end

local function loopTired()
	reset("10b time up while tired -> rest, then continue")
	R().overrides.continueOnTimeUp = true
	R().overrides.maxRepeats = 1 -- tired restarts are counted separately: must not block the continuation
	local c = startExercise("10b", "squats", 15)
	if not c then return end
	setEnd(0.2)
	timeUp(c)
	local ok = waitUntil(function() local st = state(); return st and st.rec.loop end, 600, "10b detect")
	check(ok, "time up detected as continue")
	if not ok then return end
	if not waitResting("10b") then return end
	check(state().rec.loop and state().rec.tired, "resting before continuing")
	setEnd(0.97)
	ok = waitUntil(function() return state() == nil and fitnessRunning(c) end, 1500, "10b continue")
	check(ok, "same exercise started after resting")
	local c2 = current()
	if c2 and c2.Type == "ISFitnessAction" then
		check(c2.timeToExe == 15, "continued for the first chosen time", c2.timeToExe)
	end
	check(loopCount() == 1, "loop count 1", loopCount())
	-- end cleanly: option off, time up, back to idle (the next reset must not find FitnessState)
	R().overrides.continueOnTimeUp = false
	if c2 and c2.Type == "ISFitnessAction" then waitTicks(120); timeUp(c2) end
	local idle = waitUntil(function() return p():getCurrentActionContextStateName() == "idle" end, 600, "10b idle")
	check(idle, "10b: back to idle")
end

local function loopIgnored()
	reset("10c option off")
	R().overrides.continueOnTimeUp = false
	local c = startExercise("10c", "squats", 20)
	if c then
		timeUp(c)
		waitTicks(300)
		check(state() == nil, "option off: no continue")
		check(not fitnessQueued(), "option off: exercise not restarted")
	end

	reset("10d player stops (cancel button / ESC = Java forceStop)")
	R().overrides.continueOnTimeUp = true
	c = startExercise("10d", "squats", 20)
	if c then
		c.action:forceStop()
		waitTicks(300)
		check(state() == nil, "forceStop by the player: no continue")
		check(not fitnessQueued(), "forceStop: exercise not restarted")
	end

	reset("10e player clears the queue (walk / other action)")
	R().overrides.continueOnTimeUp = true
	c = startExercise("10e", "squats", 20)
	if c then
		ISTimedActionQueue.clear(p())
		waitTicks(300)
		check(state() == nil, "queue cleared: no continue")
		check(not fitnessQueued(), "queue cleared: exercise not restarted")
	end

	reset("10f other action queued, then time up")
	R().overrides.continueOnTimeUp = true
	c = startExercise("10f", "squats", 20)
	if c then
		ISTimedActionQueue.add(RARTestAction:new(p()))
		waitTicks(10)
		timeUp(c)
		waitTicks(300)
		check(state() == nil, "other action queued: no continue")
		check(not fitnessQueued(), "other action queued: exercise not restarted")
	end
end

local function loopUI()
	reset("10g time up -> continue through the fitness window")
	R().overrides.continueOnTimeUp = true
	local pl = p()
	local ui = ISFitnessUI:new(0, 0, 600, 350, pl)
	ui:initialise()
	ui:addToUIManager()
	ISFitnessUI.instance[pl:getPlayerNum() + 1] = ui
	ui.selectedExe = "squats"
	ui:selectedNewExercise()
	ui.exeTime:setText("10")
	ui:onClick({ internal = "OK" })
	local ok = waitUntil(function() return fitnessRunning() end, 900, "10g start")
	check(ok, "exercise started from the window")
	local c = current()
	if ok and c then
		waitTicks(120)
		timeUp(c)
		ok = waitUntil(function() return state() == nil and fitnessRunning(c) end, 1200, "10g continue")
		check(ok, "same exercise started again through the window")
		local c2 = current()
		if ok and c2 then
			check(c2.timeToExe == 10, "window time kept", c2.timeToExe)
			check(c2.fitnessUI == ui, "started by the window's OK path")
			check(c2._rarChain == true, "window-started exercise marked as chain")
			check(ui.currentExercice ~= nil, "window tracks the exercise again")
			check(loopCount() == 1, "loop count 1", loopCount())
			waitTicks(60)
			ui:onClick({ internal = "CANCEL" })
			waitTicks(240)
			check(state() == nil, "CANCEL after continuing: no continue")
		end
	end
	ui:setVisible(false); ui:removeFromUIManager(); ISFitnessUI.instance[pl:getPlayerNum() + 1] = nil
end

-- 11. minutes left after a tired stop are rounded up to the fitness window's 10-minute step
-- (ISFitnessUI.lua:120-130: + adds 10 up to 60, - takes 10 down to 10, the box is not editable).
-- Bug 0.2.0: 23 or 7 minutes left were shown in the window; +/- then went to 63 or stayed at 7.
local function stepMath()
	reset("11 remaining minutes on the window step")
	local f = R().fitnessMinutes
	local function m(minutes) return minutes * 60000 end
	check(f(m(23), 60) == 30, "23 left of 60 -> 30", f(m(23), 60))
	check(f(m(7), 10) == 10, "7 left of 10 -> 10", f(m(7), 10))
	check(f(m(20), 30) == 20, "20 left -> 20 (already on the step)", f(m(20), 30))
	check(f(m(59.5), 60) == 60, "59.5 left of 60 -> 60", f(m(59.5), 60))
	check(f(m(1.2), 60) == 10, "1.2 left -> 10", f(m(1.2), 60))
	check(f(m(0.5), 60) == nil, "under 1 minute left -> no resume", f(m(0.5), 60))
	check(f(m(12), 15) == 15, "never longer than the time first chosen (15 set by code)", f(m(12), 15))
end

local function stepNoUI()
	reset("11a 23.5 minutes left (no window) -> 30, time-up continue uses the 40 first chosen")
	R().overrides.continueOnTimeUp = true
	local c = startExercise("11a", "squats", 40)
	if not c then return end
	c.endMS = nowMS() + 23.5 * 60000
	setEnd(0.2)
	local ok = waitUntil(function() local st = state(); return st and st.rec.kind == "fitness" and not st.rec.loop end, 600, "11a detect")
	check(ok, "tired stop detected")
	if not ok then return end
	check(state().rec.minutes == 30, "23.5 minutes left recorded as 30", state().rec.minutes)
	check(state().rec.chosen == 40, "first chosen time kept", state().rec.chosen)
	if not waitResting("11a") then return end
	setEnd(0.97)
	ok = waitUntil(function() return state() == nil and fitnessRunning(c) end, 1500, "11a resume")
	check(ok, "exercise resumed")
	local c2 = current()
	if not ok or not c2 then return end
	check(c2.timeToExe == 30, "resumed for 30 minutes", c2.timeToExe)
	check(c2._rarChosen == 40, "resumed exercise remembers the 40 first chosen", c2._rarChosen)
	waitTicks(120)
	timeUp(c2)
	ok = waitUntil(function() return state() == nil and fitnessRunning(c2) end, 1500, "11a continue")
	check(ok, "time up after the resume: continued")
	local c3 = current()
	if c3 and c3.Type == "ISFitnessAction" then
		check(c3.timeToExe == 40, "continued for the 40 first chosen, not the 30 remainder", c3.timeToExe)
	end
	-- end cleanly: option off, time up, back to idle
	R().overrides.continueOnTimeUp = false
	if c3 and c3.Type == "ISFitnessAction" then waitTicks(120); timeUp(c3) end
	local idle = waitUntil(function() return p():getCurrentActionContextStateName() == "idle" end, 600, "11a idle")
	check(idle, "11a: back to idle")
end

local function stepUI()
	reset("11b 7 minutes left (window) -> 10, window +/- stay on the step")
	local pl = p()
	local ui = ISFitnessUI:new(0, 0, 600, 350, pl)
	ui:initialise()
	ui:addToUIManager()
	ISFitnessUI.instance[pl:getPlayerNum() + 1] = ui
	local function close() ui:setVisible(false); ui:removeFromUIManager(); ISFitnessUI.instance[pl:getPlayerNum() + 1] = nil end
	ui.selectedExe = "squats"
	ui:selectedNewExercise()
	ui.exeTime:setText("10")
	ui:onClick({ internal = "OK" })
	local ok = waitUntil(function() return fitnessRunning() end, 900, "11b start")
	check(ok, "exercise started from the window")
	local c = current()
	if not ok or not c then close() return end
	waitTicks(120)
	c.endMS = nowMS() + 7 * 60000
	setEnd(0.2)
	ok = waitUntil(function() local st = state(); return st and st.rec.kind == "fitness" end, 600, "11b detect")
	check(ok, "tired stop detected")
	if not ok then close() return end
	check(state().rec.minutes == 10, "7 minutes left recorded as 10", state().rec.minutes)
	if not waitResting("11b") then close() return end
	setEnd(0.97)
	ok = waitUntil(function() return state() == nil and fitnessRunning(c) end, 1500, "11b resume")
	check(ok, "exercise resumed through the window")
	local c2 = current()
	if ok and c2 then
		check(c2.timeToExe == 10, "resumed for 10 minutes", c2.timeToExe)
		check(c2.fitnessUI == ui, "started by the window's OK path")
	end
	check(ui.exeTime:getInternalText() == "10", "window shows 10", ui.exeTime:getInternalText())
	-- the window's own buttons (function calls, not real clicks): stay inside 10..60 on the step
	ui:onClickTime({ internal = "TIMEPLUS" })
	check(ui.exeTime:getInternalText() == "20", "+ -> 20", ui.exeTime:getInternalText())
	ui:onClickTime({ internal = "TIMEMINUS" })
	ui:onClickTime({ internal = "TIMEMINUS" })
	check(ui.exeTime:getInternalText() == "10", "- twice -> stays at 10", ui.exeTime:getInternalText())
	waitTicks(60)
	ui:onClick({ internal = "CANCEL" })
	waitTicks(240)
	check(state() == nil, "CANCEL after the resume: no rest")
	local idle = waitUntil(function() return p():getCurrentActionContextStateName() == "idle" end, 600, "11b idle")
	check(idle, "11b: back to idle")
	close()
end

-- 12. fitness window past 60: + steps 60 -> 90 -> 120 -> 180 -> No limit (our onClickTime).
-- No limit = 60-minute chunks continued on time-up without the continue option or its limit,
-- and tired resumes without the repeat limit, until the player stops it.
local function newWindow()
	local pl = p()
	local ui = ISFitnessUI:new(0, 0, 600, 350, pl)
	ui:initialise()
	ui:addToUIManager()
	ISFitnessUI.instance[pl:getPlayerNum() + 1] = ui
	local function close() ui:setVisible(false); ui:removeFromUIManager(); ISFitnessUI.instance[pl:getPlayerNum() + 1] = nil end
	return ui, close
end

local function longSteps()
	reset("12a window steps past 60 to No limit")
	local f = R().fitnessMinutes
	local function m(minutes) return minutes * 60000 end
	check(f(m(70), 90) == 90, "70 left of 90 -> 90", f(m(70), 90))
	check(f(m(61), 120) == 90, "61 left of 120 -> 90", f(m(61), 120))
	check(f(m(100), 180) == 120, "100 left of 180 -> 120", f(m(100), 180))
	check(f(m(150), 180) == 180, "150 left of 180 -> 180", f(m(150), 180))
	local ui, close = newWindow()
	local INF = R().INFINITE
	-- what the box means: its number, or "inf" (empty box + flag, drawn as the infinity texture)
	local function txt() local v = R().windowTime(ui); return v == INF and "inf" or ui.exeTime:getInternalText() end
	local tm = getTextManager()
	local font = ui.exeTime.font or UIFont.Medium
	local need = tm:MeasureStringX(font, "180") + 12
	local base = getTextManager():getFontHeight(UIFont.Small) + 6 -- vanilla BUTTON_HGT
	check(ui.exeTime:getWidth() >= tm:MeasureStringX(font, "180"), "time box wide enough for 180", ui.exeTime:getWidth())
	check(ui.exeTime:getWidth() <= math.max(base, need) + 1, "time box not wider than 180 needs", ui.exeTime:getWidth() .. " <= " .. math.max(base, need))
	local tex = R().infTexture()
	check(tex ~= nil and tex:getWidth() > 0, "infinity texture loaded (56x30 expected)",
		tex and (tex:getWidth() .. "x" .. tex:getHeight()) or "nil")
	check(ui.plusBtn:getX() >= ui.exeTime:getX() + ui.exeTime:getWidth(), "+ button moved right of the box", ui.plusBtn:getX())
	check(txt() == "10", "window opens at 10", txt())
	local seen = {}
	for _ = 1, 9 do ui:onClickTime({ internal = "TIMEPLUS" }); seen[#seen + 1] = txt() end
	check(table.concat(seen, ",") == "20,30,40,50,60,90,120,180,inf", "+ steps", table.concat(seen, ","))
	check(ui.exeTime:getInternalText() == "", "No limit: box text empty", ui.exeTime:getInternalText())
	waitTicks(10)
	check(ui._rarInfDrawn == true, "No limit: infinity sign drawn over the box", tostring(ui._rarInfDrawn) .. " size " .. tostring(ui._rarInfSize))
	-- picture for the main session: is the sign visible, sharp enough and centred in the box?
	-- (the "shot" step hides the UI, so a full screenshot as FishingSpotInfo does)
	local shotName = "pzt_rar_nolimit_window_" .. getTimestamp() .. ".png"
	getCore():TakeFullScreenshot(shotName)
	log("SHOT", shotName, "box", ui:getAbsoluteX() + ui.exeTime:getX(), ui:getAbsoluteY() + ui.exeTime:getY(),
		ui.exeTime:getWidth() .. "x" .. ui.exeTime:getHeight(), "sign", tostring(ui._rarInfSize))
	waitTicks(10)
	ui:onClickTime({ internal = "TIMEPLUS" })
	check(txt() == "inf", "+ at No limit stays", txt())
	ui:onClickTime({ internal = "TIMEMINUS" })
	check(txt() == "180", "- from No limit -> 180", txt())
	waitTicks(5)
	check(ui._rarInfDrawn == false, "180: no infinity sign drawn", tostring(ui._rarInfDrawn))
	ui.exeTime:setText("23")
	ui:onClickTime({ internal = "TIMEPLUS" })
	check(txt() == "30", "off-list 23, + -> 30", txt())
	ui.exeTime:setText("13")
	ui:onClickTime({ internal = "TIMEMINUS" })
	check(txt() == "10", "off-list 13, - -> 10 (vanilla gave 3)", txt())
	-- 120 through the vanilla OK path: a plain vanilla action
	ui.exeTime:setText("120")
	ui.selectedExe = "squats"
	ui:selectedNewExercise()
	ui:onClick({ internal = "OK" })
	local ok = waitUntil(function() return fitnessRunning() end, 900, "12a start")
	check(ok, "120-minute exercise started")
	local c = current()
	if ok and c then
		check(c.timeToExe == 120, "timeToExe 120", c.timeToExe)
		check(math.abs((c.endMS - c.startMS) - 120 * 60000) < 1, "endMS = start + 120 min")
		check(c._rarInfinite == nil, "not marked no-limit")
		waitTicks(60)
		ui:onClick({ internal = "CANCEL" })
		waitTicks(240)
	end
	local idle = waitUntil(function() return p():getCurrentActionContextStateName() == "idle" end, 600, "12a idle")
	check(idle, "12a: back to idle")
	close()
end

local function noLimitUI()
	reset("12b No limit through the window: continues past the option and both limits")
	R().overrides.continueOnTimeUp = false -- No limit ignores it
	R().overrides.maxLoops = 1
	R().overrides.maxRepeats = 1
	local ui, close = newWindow()
	local INF = R().INFINITE
	ui.selectedExe = "squats"
	ui:selectedNewExercise()
	R().setWindowTime(ui, INF)
	ui:onClick({ internal = "OK" })
	check(R().windowTime(ui) == INF and ui.exeTime:getInternalText() == "", "No limit back in the box after OK (empty text)", ui.exeTime:getInternalText())
	local ok = waitUntil(function() return fitnessRunning() end, 900, "12b start")
	check(ok, "No limit exercise started")
	local c = current()
	if not ok or not c then close() return end
	check(c._rarInfinite == true, "marked no-limit")
	check(c.timeToExe == 60, "runs in 60-minute chunks", c.timeToExe)
	-- two time-ups: continued both times (option off, maxLoops 1)
	for i = 1, 2 do
		waitTicks(120)
		timeUp(c)
		ok = waitUntil(function() return state() == nil and fitnessRunning(c) end, 1500, "12b continue " .. i)
		check(ok, "time up " .. i .. ": continued")
		local c2 = current()
		if not ok or not c2 then close() return end
		check(c2._rarInfinite == true and c2.timeToExe == 60, "continued chunk is no-limit, 60 min " .. i, tostring(c2._rarInfinite) .. " " .. tostring(c2.timeToExe))
		check(c2.fitnessUI == ui, "continued through the window " .. i)
		check(loopCount() == i, "loop count " .. i, loopCount())
		c = c2
	end
	-- two tired stops: rest and resume both times (maxRepeats 1)
	for i = 1, 2 do
		waitTicks(120)
		setEnd(0.2)
		ok = waitUntil(function() local st = state(); return st and st.rec.kind == "fitness" and not st.rec.loop end, 600, "12b tired " .. i)
		check(ok, "tired stop " .. i .. " detected")
		if not ok then close() return end
		check(state().rec.infinite == true and state().rec.minutes == 60, "tired " .. i .. ": no-limit, new 60 chunk", state().rec.minutes)
		if not waitResting("12b " .. i) then close() return end
		setEnd(0.97)
		ok = waitUntil(function() return state() == nil and fitnessRunning(c) end, 1500, "12b resume " .. i)
		check(ok, "tired " .. i .. ": resumed (repeat limit 1 ignored)")
		local c2 = current()
		if not ok or not c2 then close() return end
		check(c2._rarInfinite == true, "resumed exercise still no-limit " .. i)
		check(R().windowTime(ui) == INF, "window still on No limit " .. i, ui.exeTime:getInternalText())
		waitTicks(5)
		check(ui._rarInfDrawn == true, "infinity sign drawn after resume " .. i, tostring(ui._rarInfDrawn))
		c = c2
	end
	-- the player stops it: CANCEL ends the loop
	waitTicks(60)
	ui:onClick({ internal = "CANCEL" })
	waitTicks(300)
	check(state() == nil, "CANCEL: no continue")
	check(not fitnessQueued(), "CANCEL: exercise not restarted")
	local idle = waitUntil(function() return p():getCurrentActionContextStateName() == "idle" end, 600, "12b idle")
	check(idle, "12b: back to idle")
	close()
end

local function noLimitNoUI()
	reset("12c No limit without the window, then the player clears the queue")
	R().overrides.continueOnTimeUp = false
	local c = startExercise("12c", "squats", 60)
	if not c then return end
	c._rarInfinite = true
	c._rarChosen = 60
	timeUp(c)
	local ok = waitUntil(function() return state() == nil and fitnessRunning(c) end, 1500, "12c continue")
	check(ok, "continued without the window")
	local c2 = current()
	if ok and c2 then
		check(c2._rarInfinite == true and c2.timeToExe == 60, "no-limit chunk again", tostring(c2._rarInfinite) .. " " .. tostring(c2.timeToExe))
		waitTicks(120)
		ISTimedActionQueue.clear(p())
		waitTicks(300)
		check(state() == nil, "queue cleared: no continue")
		check(not fitnessQueued(), "queue cleared: exercise not restarted")
	end
	local idle = waitUntil(function() return p():getCurrentActionContextStateName() == "idle" end, 600, "12c idle")
	check(idle, "12c: back to idle")
end

------------------------------------------------------------------ driver
local SCENARIOS = {
	{ "fitnessUI", fitnessUI }, { "fitnessNoUI", fitnessNoUI }, { "chop", chop }, { "areaTasks", areaTasks },
	{ "zombie", zombie }, { "playerCancel", playerCancel }, { "pain", pain }, { "restOnly", restOnly }, { "limits", limits },
	{ "loopNoUI", loopNoUI }, { "loopTired", loopTired }, { "loopIgnored", loopIgnored }, { "loopUI", loopUI },
	{ "stepMath", stepMath }, { "stepNoUI", stepNoUI }, { "stepUI", stepUI },
	{ "longSteps", longSteps }, { "noLimitUI", noLimitUI }, { "noLimitNoUI", noLimitNoUI },
	{ "end", function() reset("end") end },
}

-- one coroutine per scenario: an error ends that scenario only (no yield across pcall)
function T.onTick()
	if T.done then return end
	if not T.co then
		T.idx = (T.idx or 0) + 1
		local sc = SCENARIOS[T.idx]
		if not sc then
			T.scenario = "summary"
			log("SUMMARY pass=" .. T.pass .. " fail=" .. T.fail)
			T.done = true
			Events.OnTick.Remove(T.onTick)
			return
		end
		T.co = coroutine.create(sc[2] or function() PZTest.fail("scenario " .. tostring(sc[1]) .. ": function is nil (defined below the scenario list?)") end)
	end
	local ok, err = coroutine.resume(T.co)
	if not ok then check(false, "scenario error", err) end
	if not ok or coroutine.status(T.co) == "dead" then T.co = nil end
end

-- T.start("noLimitUI,stepUI") runs only those scenarios (plus "end"); no argument runs them all
function T.start(only)
	only = only or (PZTest and PZTest.arg and PZTest.arg("only"))
	if only and only ~= "" then
		local want, keep = {}, {}
		for n in string.gmatch(only, "[^,%s]+") do want[n] = true end
		for _, sc in ipairs(SCENARIOS) do if want[sc[1]] or sc[1] == "end" then keep[#keep + 1] = sc end end
		for i = #SCENARIOS, 1, -1 do SCENARIOS[i] = nil end
		for i, sc in ipairs(keep) do SCENARIOS[i] = sc end
		log("only", only, #keep .. " scenarios")
	end
	T.pass, T.fail, T.done, T.idx, T.co = 0, 0, false, 0, nil
	T.startedAt = getTimestamp()
	check(R() ~= nil and R().installed, "mod installed")
	check(AreaTasks ~= nil and R().areaInstalled, "AreaTasks adapter installed")
	Events.OnTick.Remove(T.onTick)
	Events.OnTick.Add(T.onTick)
	log("started")
end

function T.poll()
	if T.done then
		log("done pass=" .. T.pass .. " fail=" .. T.fail)
		return
	end
	if getTimestamp() - (T.startedAt or 0) > 2400 then
		check(false, "overall timeout")
		Events.OnTick.Remove(T.onTick)
		return
	end
	log("running", T.scenario, "pass=" .. T.pass, "fail=" .. T.fail)
	PZTest.step("wait 300")
	PZTest.step("lua RARTest.poll()")
end
