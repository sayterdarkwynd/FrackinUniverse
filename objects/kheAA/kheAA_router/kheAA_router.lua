require "/scripts/kheAA/transferUtil.lua"

function init()
	transferUtil.init()
	initVars()
	message.setHandler("sendConfig", sendConfig)
	message.setHandler("setFilters", function (_, _, types) storage.filterType = types end)
	message.setHandler("setInverts", function (_, _, inverted) storage.filterInverted = inverted end)
	message.setHandler("setInvertSlots", function (_, _, inverted) storage.invertSlots = inverted end)
	message.setHandler("setInputSlots", function (msg, _, slots) storage.inputSlots = slots end)
	message.setHandler("setOutputSlots", function (msg, _, slots) storage.outputSlots = slots end)
	-- 'Even Split'
	message.setHandler("setRR", function (msg, _, rr) storage.roundRobin = rr end)
	-- 'Slot Split'
	message.setHandler("setRRS", function (msg, _, rrs)
		storage.roundRobinSlots = rrs
		if rrs then storage.onlyStack = false end
	end)
	--'Leave One'
	message.setHandler("setLO", function (msg, _, leaveOne) storage.leaveOne = leaveOne end)
	--'Stack Only'
	message.setHandler("setOS", function (msg, _, onlyStack)
		storage.onlyStack = onlyStack
		if onlyStack then storage.roundRobinSlots = false end
	end)
	object.setInteractive(true)
end

function update(dt)
	deltatime = (deltatime or 0) + dt;
	if deltatime < 1 + (storage.backflow or 0) then
		storage.backflow=math.max(0,(storage.backflow or 0)-dt)
		return
	end
	deltatime = 0
	self.routerItems=world.containerItems(entity.id())
	-- local nodeUpdatePassed=transferUtil.updateNodeLists()
	transferUtil.updateNodeLists()

	-- if (not nodeUpdatePassed) and transferUtil.powerLevel(transferUtil.vars.logicNode) then
	if transferUtil.powerLevel(transferUtil.vars.logicNode) then
		backflowInstances=0
		routeItems(dt)
		if backflowInstances>0 then
			storage.backflow=math.min((storage.backflow or 0)+(backflowInstances*dt*2),60.0)
			local vol=(storage.backflow/60.0)
			animator.setSoundVolume("alarm2",vol,0)
			vol=math.min(vol*3,1.0)
			animator.setSoundVolume("alarm",vol,0)
			animator.playSound((storage.backflow>=40 and "alarm2") or "alarm")
			animator.setAnimationState("routerState","throttled")
		else
			animator.setAnimationState("routerState","on")
			storage.backflow=0
		end
		object.setOutputNodeLevel(transferUtil.vars.outDataNode,util.tableSize(transferUtil.vars.inContainers)>0)
	else
		animator.setAnimationState("routerState","off")
		object.setOutputNodeLevel(transferUtil.vars.outDataNode,false)
	end
end

function initVars()
	self.routerItems={}
	transferUtil.vars.isRouter=true
	-- transferUtil.vars.isRelayNode=true
	transferUtil.vars.inContainers={}
	transferUtil.vars.outContainers={}
	if storage.inputSlots == nil then
		storage.inputSlots = {}
	end
	if storage.outputSlots == nil then
		storage.outputSlots = {}
	end
	if storage.filterInverted == nil then
		storage.filterInverted={}
		for i=1,5 do
			storage.filterInverted[i]=false;
		end
	end
	if storage.filterType == nil then
		storage.filterType={}
		for i=1,5 do
			storage.filterType[i]=-1;
		end
	end
	if not storage.invertSlots then
		storage.invertSlots={false,false}
	end
	if storage.roundRobinSlots and storage.onlyStack then
		storage.onlyStack=false
	end
	self.init=true
end

function sendConfig()
	if not storage.inputSlots then
		storage.inputSlots = {}
	end
	if not storage.outputSlots then
		storage.outputSlots = {}
	end
	if not storage.filterInverted then
		storage.filterInverted={}
		for i=1,5 do
			storage.filterInverted[i]=false;
		end
	end
	if not storage.filterType then
		storage.filterType={}
		for i=1,5 do
			storage.filterType[i]=-1
		end
	end
	if not storage.invertSlots then
		storage.invertSlots={false,false}
	end
	return {storage.inputSlots,storage.outputSlots,storage.filterInverted,storage.filterType,storage.invertSlots,storage.roundRobin or false,storage.roundRobinSlots or false,storage.leaveOne or false,storage.onlyStack or false}
end

-- A static limit is authoritative only without a builder. With a builder
-- it merely tells us when a read-only check might be worth its cost.
local function stackRule(name)
  local path = root.itemFile(name)
  if not path then return end
  local cfg = root.assetJson(path)
  if not cfg or cfg.itemName ~= name then return end
  local n = cfg.maxStack
  if n == nil then n = root.assetJson("/items/defaultParameters.config:defaultMaxStack") end
  if type(n) ~= "number" or n <= 0 or n % 1 ~= 0 then return end
  return {limit = n, probe = cfg.builder}
end

local function plain(v)
  return v.parameters == nil or (type(v.parameters) == "table" and next(v.parameters) == nil)
end

-- A one-unit fit query considers existing stacks before empty cells.
-- A result pointing at an occupied cell says nothing about later cells.
-- Only keep counts of plain stacks that were present during the query.
local function fullStackCounts(api, id, name)
  local before = api.containerItems(id)
  if type(before) ~= "table" then return end
  local fit = api.containerItemsFitWhere(id, {name=name, count=1, parameters={}})
  if not fit or type(fit.slots) ~= "table" then return end
  local first = fit.slots[1]
  if fit.leftover == 0 then
    if type(first) ~= "number" or first < 0 or first % 1 ~= 0
        or first >= api.containerSize(id) or next(fit.slots, 1) then return end
    if before[first+1] or api.containerItemAt(id, first) then return end
  elseif fit.leftover ~= 1 or next(fit.slots) ~= nil then
    return -- Unknown response format.
  end
  local counts = {}
  for k, v in pairs(before) do
    if v.name == name and plain(v) then counts[k-1] = v.count end
  end
  return counts
end

local function slotAccess()
  local stack, slots = storage.onlyStack, storage.outputSlots
  if not stack and not (slots and next(slots)) then return world, validOutputSlot end

  local api, valid = world, validOutputSlot
  local proxy = setmetatable({}, {__index = api})
  local rules, snapshots, checked = {}, {}, {}
  local skipProbe = {}
  local inputs = transferUtil.vars.inContainers or {}

  local function invalidate(id)
    snapshots[id], checked[id] = nil, nil
  end

  local function full(id, slot, item, other)
    if type(other.count) ~= "number" then return false end
    local limit = other.parameters and other.parameters.maxStack
    if limit ~= nil then
      return type(limit) == "number" and limit > 0 and limit % 1 == 0 and other.count >= limit
    end
    local name = other.name
    local rule = rules[name]
    if rule == nil then
      local ok, value = pcall(stackRule, name)
      rule = ok and value or false
      rules[name] = rule
    end
    if not rule or other.count < rule.limit then return false end
    if not rule.probe then return true end
    if skipProbe[id] == name or not api.containerItemsFitWhere
        or not plain(item) or not plain(other) then return false end
    local info = checked[id]
    if not info or info.name ~= name then
      local ok, counts = pcall(fullStackCounts, api, id, name)
      if not ok or not counts then
        -- Avoid repeating an inconclusive scan in a partially filled chest.
        -- This can only disable the shortcut. FU still tries each insertion.
        skipProbe[id] = name
        return false
      end
      info = {name=name, counts=counts}
      checked[id] = info
    end
    return info.counts[slot] == other.count
  end

  -- Stack Only uses a snapshot to skip empty or incompatible slots.
  -- Every possible match still gets a live read before insertion.
  local function read(id, slot)
    if not stack or inputs[id] then return api.containerItemAt(id, slot) end
    local items = snapshots[id]
    if not items then
      items = api.containerItems(id)
      if not items then return api.containerItemAt(id, slot) end
      snapshots[id] = items
    end
    return items[slot + 1]
  end
  if stack then proxy.containerItemAt = read end
  function proxy.containerPutItemsAt(id, item, slot)
    if stack then
      local snapshot = snapshots[id]
      local seen = snapshot and snapshot[slot + 1]
      if seen and seen.name and item.name and seen.name ~= item.name then return item end
    end
    -- Check a possible match against live data. Never remember failed
    -- insertions, and never start a new stack if the target just emptied.
    local other = api.containerItemAt(id, slot)
    if stack and not other then
      invalidate(id)
      return item
    end
    if other and other.name and item.name then
      if other.name ~= item.name then
        invalidate(id)
        return item
      end
      if full(id, slot, item, other) then return item end
    end
    invalidate(id)
    return api.containerPutItemsAt(id, item, slot)
  end
  function proxy.containerTakeNumItemsAt(id, ...)
    invalidate(id)
    return api.containerTakeNumItemsAt(id, ...)
  end
  function proxy.containerAddItems(id, ...)
    invalidate(id)
    return api.containerAddItems(id, ...)
  end

  -- Cache only the answer of the original FU slot selector, including
  -- inverted lists. Do not change the order in which the router visits slots.
  local selected = {}
  local function isSelected(slot)
    if selected[slot] == nil then selected[slot] = valid(slot) end
    return selected[slot]
  end
  return proxy, isSelected
end

function routeItems(dt)
	if not self.init then return end
	if transferUtil.disabled then return end
	if util.tableSize(transferUtil.vars.inContainers) == 0 then return end

	local outputSizeG = util.tableSize(transferUtil.vars.outContainers)
	if outputSizeG == 0 then return end

	-- Keep the optimized API local to this invocation.
	local world, validOutputSlot = slotAccess()

	for sourceContainer,sourcePos in pairs(transferUtil.vars.inContainers or {}) do
		local outputSize = outputSizeG
		local sourceAwake,ping1=transferUtil.containerAwake(sourceContainer,sourcePos)
		if ping1 ~= nil then
			sourceContainer=ping1
		end

		local sourceItems=world.containerItems(sourceContainer)

		if sourceItems then
			for indexIn,item in pairs(sourceItems or {}) do
				if (not storage.leaveOne) or (item.count > 1) then
					if storage.leaveOne then
						item.count = item.count - 1
					end
					local pass,mod = checkFilter(item)
					if pass and ((not storage.roundRobin) or (item.count>=(mod*outputSizeG))) then
						local outputSlotCountG = util.tableSize(storage.outputSlots)
						local originalCount=item.count
						if storage.roundRobin then
							local buffer
							buffer=math.floor(item.count/outputSizeG)
							buffer=math.floor(buffer-(buffer%mod))
							item.count = math.floor(buffer)
						end
						if storage.roundRobinSlots and not storage.invertSlots[2] and outputSlotCountG>0 then
							local buffer
							buffer=math.floor(item.count/outputSlotCountG)
							buffer=math.floor(buffer-(buffer%mod))
							item.count = math.floor(buffer)
						end
						item.count = item.count - (item.count % mod)
						for targetContainer,targetPos in pairs(transferUtil.vars.outContainers or {}) do
							local targetAwake,ping2=transferUtil.containerAwake(targetContainer,targetPos)
							if ping2 ~= nil then
								targetContainer=ping2
							end
							if targetAwake == true and sourceAwake == true then
								local containerSize=world.containerSize(targetContainer)
								local outputSlotsBuffer={}

								for _,v in pairs(storage.outputSlots) do
									if v <= containerSize then
										table.insert(outputSlotsBuffer,v)
									end
								end

								local outputSlotCount=util.tableSize(outputSlotsBuffer)

								local subCount=item.count
								if storage.roundRobinSlots and storage.invertSlots[2] then
									outputSlotCount=containerSize-outputSlotCount
									local buffer
									buffer=math.floor(item.count/outputSlotCount)
									buffer=math.floor(buffer-(buffer%mod))
									item.count = math.floor(buffer)
								end

								if ((#storage.outputSlots==0) or (#outputSlotsBuffer>0)) and validInputSlot(indexIn) then
									if (outputSlotCount > 0) or storage.onlyStack then
										local buffer=item.count * ((storage.roundRobin and outputSize) or 1) * ((storage.roundRobinSlots and outputSlotCount) or 1)
										if item.count>0 and buffer<=originalCount then
											for indexOut=1,containerSize do
												if validOutputSlot(indexOut) then
													if (storage.onlyStack) and (not world.containerItemAt(targetContainer,indexOut-1)) then
														if (not storage.roundRobinSlots) and (storage.roundRobin) then
															break
														end
													else
														local leftOverItems=world.containerPutItemsAt(targetContainer,item,indexOut-1)
														if leftOverItems then
															local leftCount=item.count-leftOverItems.count
															if leftCount>0 then
																world.containerTakeNumItemsAt(sourceContainer,indexIn-1,leftCount)
																originalCount=originalCount-leftCount
															end
															if not storage.roundRobinSlots then
																if not storage.roundRobin then
																	item = leftOverItems
																else
																	--break--commenting out until someone says something about a bug to do with it. this was causing transfers to abort w/o transferring past first item
																end
															end
														else
															local itemBefore=world.containerItemAt(sourceContainer,indexIn-1)
															if not itemBefore then
																break
															end
															world.containerTakeNumItemsAt(sourceContainer,indexIn-1,item.count)
															originalCount=originalCount-item.count
															if not (storage.roundRobinSlots) then
																break
															end
														end
													end
												end
											end
										end
									else
										if item.count>0 then
											--world.containerStackItems() attempts to add items to an existing stack. fails otherwise. returns leftovers
											local test=world.containerItemsCanFit(targetContainer,item)
											if test>0 then
												local leftOverItems=world.containerAddItems(targetContainer,item)
												if leftOverItems then
													local tempQuantity=item.count-leftOverItems.count
													if tempQuantity > 0 then
														world.containerTakeNumItemsAt(sourceContainer,indexIn-1,tempQuantity)
														item=leftOverItems
													else
														backflowInstances=backflowInstances+1
													end
												else
													world.containerTakeNumItemsAt(sourceContainer,indexIn-1,item.count)
													if not storage.roundRobin then
														item.count=0
													end
												end
											else
												backflowInstances=backflowInstances+1
											end
										end
									end
								end
								if storage.roundRobinSlots and storage.invertSlots[2] then
									item.count=subCount
								end
							end
							outputSize=outputSize-1
						end
					end
				end
			end
		end
	end
end

function checkFilter(item)
	if not transferUtil.itemTypes then
		transferUtil.initTypes()
	end
	routerItems=world.containerItems(entity.id())
	if util.tableSize(routerItems) == 0 then
		return true, 1
	end
	local invertcheck = nil     -- Inverted conditions are match-all
	local noninvertcheck = nil  -- Non-inverted conditions are match-any
	local mod = nil             -- Stack comparison check is match-any (first match has priority)
	for slot,rItem in pairs(routerItems) do
		if not noninvertcheck or storage.filterInverted[slot] then
			local result = false
			local fType = storage.filterType[slot]
			if fType == -1 and transferUtil.compareItems(rItem, item) then
				result = true
			elseif fType == 0 and transferUtil.compareTypes(rItem, item) then
				result = true
			elseif fType == 1 and transferUtil.compareCategories(rItem, item) then
				result = true
			end
			if storage.filterInverted[slot] then
				result = not result
				invertcheck = result
				if not result then return false end
			else
				noninvertcheck = result
			end
			if result and not mod then
				mod = rItem.count
			end
		end
	end
	return (noninvertcheck and invertcheck)
		or (noninvertcheck == nil and invertcheck)
		or (noninvertcheck and invertcheck == nil),
		mod or 1
end


function validInputSlot(slot)
	if not storage.inputSlots then return false end
	if util.tableSize(storage.inputSlots) == 0 then return true end
	return (transferUtil.tFirstIndex(slot,storage.inputSlots)>0) == not storage.invertSlots[1]
end

function validOutputSlot(slot)
	if not storage.outputSlots then return false end
	if util.tableSize(storage.outputSlots) == 0 then return true end
	return (transferUtil.tFirstIndex(slot,storage.outputSlots)>0) == not storage.invertSlots[2]
end
