--[[
    @file    CarryController.luau
    @author  manik
    @date    2025

    @summary
    Cursor-aimed F-key pickup and drop for resource items.

    @description
    Raycasts from the camera through the mouse/center of the screen. When
    the player presses F while pointing at a pickup-able item within range,
    it fires the appropriate server remote to add one unit to their bag
    and destroy the world item. Pressing F while NOT looking at a valid
    target drops all carried items at the player's feet. The inventory UI
    is updated automatically by the server's ResourcesChanged signal.

    Hovering over a world item with the cursor highlights it and shows a
    floating label with the item name and the F-key prompt.

    @exports
    - CarryController (Knit Controller)
]]

-- // VARIABLES // --

-- | Services | --
local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

-- | Modules | --
local Knit = require(ReplicatedStorage.Packages.Knit)
local ServerRole = require(ReplicatedStorage.Shared.ServerRole)

-- | Objects | --
local CarryController = Knit.CreateController({
	Name = "CarryController",
})

-- | Configuration | --
-- Rules deciding what counts as a pickup target here.
local PICKUP_KEY = Enum.KeyCode.F
local PICKUP_RANGE = 12
local PICKUP_COOLDOWN = 0.2
local RAY_LENGTH = 128
-- Drag bounds: how far and between which heights a target may be dragged.
local ITEM_DRAG_MAX_HORIZONTAL_DISTANCE = 20
local BODY_DRAG_MAX_HORIZONTAL_DISTANCE = 24
local DRAG_MIN_HEIGHT_FROM_ROOT = -3
local DRAG_MAX_HEIGHT_FROM_ROOT = 14
local DRAG_MIN_CAMERA_DEPTH = 6
local DRAG_MAX_CAMERA_DEPTH = 40
-- Hard cap above the actual ground found via downward raycast..
-- Must be high enough to lift items into the shredder (~5 studs tall)..
-- but prevent sky-dragging when standing on top of item stacks.
local DRAG_MAX_HEIGHT_ABOVE_GROUND = 9
-- How often (seconds) to refresh the cached ground height cache..
-- Raycasting every frame is wasteful; the ground rarely moves anyway..
local DRAG_GROUND_REFRESH_INTERVAL = 0.4
local HOVER_EMISSIVE = Color3.fromRGB(160, 220, 255)
local BAG_TOOL_NAME = "Carry Bag"

-- | State Management | --
local localPlayer = Players.LocalPlayer
-- KnitStart-resolved sibling service and controller handles
local gameStateController: any = nil
local harvestService: any = nil
local forageService: any = nil
local inventoryService: any = nil
local lifeService: any = nil
-- Hover state — the model under the cursor plus its highlight and name tag
local lastPickupTime = 0
local hoveredModel: Model? = nil
local hoverHighlight: Highlight? = nil
local hoverNameGui: BillboardGui? = nil

-- Active drag — the model, resource, or body being dragged plus its target part
local draggingModel: Model? = nil
local draggingResourceName: string? = nil
local draggingBodyPlayer: Player? = nil
local dragTarget: BasePart? = nil
local dragCameraDepth: number? = nil
local lastDragTargetSent = 0

-- Cached ground height at the player's XZ position. Refreshed
-- periodically (not every frame) to avoid per-frame raycasts.
local cachedGroundY: number? = nil
local lastGroundRefresh = 0
-- Reusable raycast params for ground detection (avoid per-frame allocation).
local groundRayParams = RaycastParams.new()
groundRayParams.FilterType = Enum.RaycastFilterType.Exclude

-- | Helpers | --

--[[
    @summary  Return true when the player is holding the Carry Bag tool.
]]
local function _isHoldingCarryBag(): boolean
	local character = localPlayer.Character
	if not character then
		return false
	end
	return character:FindFirstChild(BAG_TOOL_NAME) ~= nil
end

-- // FUNCTIONS // --

--[[
    @summary  Walk up an instance's parent chain to find the pickup model.
    @param    instance  Instance  -- mouse-hit instance
    @returns  Model?, string?  -- the pickup model and the resource name
]]
local function findPickupModel(instance: Instance): (Model?, string?)
	local current = instance
	while current do
		if current:IsA("Model") then
			local resource = current:GetAttribute("Resource")
			local wood = current:GetAttribute("PickupResource")
			local forage = current:GetAttribute("ForageResource")
			local name = resource or wood or forage
			if name and typeof(name) == "string" then
				return current, name
			end
		end
		current = current.Parent
	end
	return nil, nil
end

-- Body models are never pickup resources. They are identified only by their
-- owning Player and authoritative replicated life-state attribute.
--[[
    @summary  Resolve the ancestor character model and player for an
              instance hit by the mouse.
    @param    instance  Instance  -- mouse-hit instance
    @returns  Model?, Player?  -- only when that player's LifeState is
              Downed or Eliminated (never the local player)
]]
local function findBodyModel(instance: Instance): (Model?, Player?)
	local model = instance:FindFirstAncestorOfClass("Model")
	local player = model and Players:GetPlayerFromCharacter(model)
	if not model or not player or player == localPlayer then
		return nil, nil
	end
	local state = model:GetAttribute("LifeState")
	if state == "Downed" or state == "Eliminated" then
		return model, player
	end
	return nil, nil
end

--[[
    @summary  Get the current camera and build a ray from it through the mouse.
    @returns  BasePart?, Vector3?  -- hit part and world position
]]
local function getMouseRay(): (BasePart?, Vector3?)
	local camera = workspace.CurrentCamera
	if not camera then
		return nil
	end

	local character = localPlayer and localPlayer.Character
	local mousePos = UserInputService:GetMouseLocation()
	local ray = camera:ViewportPointToRay(mousePos.X, mousePos.Y, 0)

	local raycastParams = RaycastParams.new()
	raycastParams.FilterType = Enum.RaycastFilterType.Exclude
	local filterList: {Instance} = {}
	if character then
		table.insert(filterList, character)
	end
	raycastParams.FilterDescendantsInstances = filterList

	local result = workspace:Raycast(ray.Origin, ray.Direction * RAY_LENGTH, raycastParams)
	if not result then
		return nil
	end
	return result.Instance, result.Position
end
--cuh
--[[
    @summary  Check whether the mouse cursor is currently over any UI element.
    @returns  boolean
]]
local function isMouseOverGui(): boolean
	local mouse = UserInputService:GetMouseLocation()
	local playerGui = localPlayer:FindFirstChild("PlayerGui")
	if not playerGui then
		return false
	end
	local objects = playerGui:GetGuiObjectsAtPosition(mouse.X, mouse.Y)
	for _, gui in ipairs(objects) do
		if gui:IsA("GuiObject") and gui.Visible then
			-- Exclude our own hover BillboardGui so it doesn't block interactions.
			local layer = gui:FindFirstAncestorOfClass("BillboardGui")
			if layer and layer.Name == "CarryHoverLabel" then
				continue
			end
			-- Exclude fully-transparent frames (invisible containers/overlays)
			if gui:IsA("Frame") and gui.BackgroundTransparency >= 1 then
				continue
			end
			-- Exclude text labels with fully transparent text AND background
			if gui:IsA("TextLabel") and gui.TextTransparency >= 1 and gui.BackgroundTransparency >= 1 then
				continue
			end
			-- Exclude images with fully transparent image AND background
			if gui:IsA("ImageLabel") and gui.ImageTransparency >= 1 and gui.BackgroundTransparency >= 1 then
				continue
			end
			return true
		end
	end
	return false
end

--[[
    @summary  Check whether the player is close enough to the pickup target here.
    @param    model  Model  -- the hovered pickup model
    @returns  boolean
]]
local function isInRange(model: Model): boolean
	local character = localPlayer and localPlayer.Character
	local rootPart = character and character:FindFirstChild("HumanoidRootPart")
	if not rootPart or not rootPart:IsA("BasePart") then
		return false
	end

	local targetPos = model:GetPivot().Position
	return (rootPart.Position - targetPos).Magnitude <= PICKUP_RANGE
end

--[[
    @summary  Find the best BasePart in a model to use as the hover anchor.
    @param    model  Model
    @returns  BasePart?
]]
local function getModelAnchor(model: Model): BasePart?
	if model.PrimaryPart then
		return model.PrimaryPart
	end
	return model:FindFirstChildWhichIsA("BasePart", true)
end

--[[
    @summary  Remove the current hover highlight and label.
]]
local function clearHover()
	if hoverHighlight then
		hoverHighlight:Destroy()
		hoverHighlight = nil
	end
	if hoverNameGui then
		hoverNameGui:Destroy()
		hoverNameGui = nil
	end
	hoveredModel = nil
end

--[[
    @summary  Show a soft blue outline and a floating name label on a model.
    @param    model        Model    -- the model to highlight
    @param    resourceName string   -- the display name
    @param    promptText   string?  -- action text for the label
]]
local function setHover(model: Model, resourceName: string, promptText: string?)
	promptText = promptText or "[F] Pickup"

	if hoveredModel == model and hoverNameGui then
		local background = hoverNameGui:FindFirstChild("LabelBackground")
		if background then
			local prompt = background:FindFirstChild("PromptLabel")
			if prompt and prompt:IsA("TextLabel") then
				prompt.Text = promptText
			end
		end
		return
	end
	clearHover()
	hoveredModel = model

	local highlight = Instance.new("Highlight") :: Highlight
	highlight.Name = "CarryHoverHighlight"
	highlight.Adornee = model
	highlight.FillColor = HOVER_EMISSIVE
	highlight.OutlineColor = HOVER_EMISSIVE
	highlight.FillTransparency = 0.85
	highlight.OutlineTransparency = 0.3
	highlight.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
	highlight.Parent = model
	hoverHighlight = highlight

	local anchor = getModelAnchor(model)
	if not anchor then
		return
	end

	local nameGui = Instance.new("BillboardGui") :: BillboardGui
	nameGui.Name = "CarryHoverLabel"
	nameGui.Adornee = anchor
	nameGui.Size = UDim2.new(0, 220, 0, 52)
	nameGui.SizeOffset = Vector2.new(0, 0.5)
	nameGui.StudsOffset = Vector3.new(0, 2.2, 0)
	nameGui.AlwaysOnTop = true
	nameGui.ClipsDescendants = false
	nameGui.Parent = Players.LocalPlayer:WaitForChild("PlayerGui")
	hoverNameGui = nameGui

	local background = Instance.new("Frame")
	background.Name = "LabelBackground"
	background.Size = UDim2.new(1, 0, 1, 0)
	background.BackgroundColor3 = Color3.fromRGB(32, 34, 40)
	background.BackgroundTransparency = 0.15
	background.BorderSizePixel = 0
	background.Parent = nameGui

	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0, 8)
	corner.Parent = background

	local stroke = Instance.new("UIStroke")
	stroke.Color = HOVER_EMISSIVE
	stroke.Thickness = 1.5
	stroke.Parent = background

	local label = Instance.new("TextLabel")
	label.Name = "NameLabel"
	label.Size = UDim2.new(1, -8, 0.55, 0)
	label.Position = UDim2.new(0, 4, 0, 4)
	label.BackgroundTransparency = 1
	label.Text = resourceName
	label.TextColor3 = Color3.fromRGB(255, 255, 255)
	label.Font = Enum.Font.GothamBold
	label.TextSize = 18
	label.TextXAlignment = Enum.TextXAlignment.Center
	label.TextYAlignment = Enum.TextYAlignment.Center
	label.Parent = background

	local prompt = Instance.new("TextLabel")
	prompt.Name = "PromptLabel"
	prompt.Size = UDim2.new(1, -8, 0.4, 0)
	prompt.Position = UDim2.new(0, 4, 0.55, 0)
	prompt.BackgroundTransparency = 1
	prompt.Text = promptText
	prompt.TextColor3 = Color3.fromRGB(180, 220, 255)
	prompt.Font = Enum.Font.GothamBold
	prompt.TextSize = 14
	prompt.TextXAlignment = Enum.TextXAlignment.Center
	prompt.TextYAlignment = Enum.TextYAlignment.Center
	prompt.Parent = background
end

--[[
    @summary  Release the currently dragged item.
]]
local function stopDrag()
	if draggingBodyPlayer then
		if lifeService then lifeService:RequestBodyDragStop() end
	elseif inventoryService then
		inventoryService:RequestDragStop()
	end
	draggingModel = nil
	draggingResourceName = nil
	draggingBodyPlayer = nil
	dragTarget = nil
	dragCameraDepth = nil
	cachedGroundY = nil
	lastGroundRefresh = 0
end

--[[
    @summary  Find the real ground Y at the player's XZ position.
    @desc     Raycasts straight down from above the player. If the ray
              hits a pickup-able item (not real ground), continues
              raycasting from below that item until real ground is found.
              This prevents standing on item stacks from inflating the
              ground height, without scanning all workspace descendants.
    @param    rootPosition  Vector3  -- player XZ position to probe
    @param    character     Model    -- excluded from the raycast
    @returns  number  -- the ground Y, or the player's Y as fallback
]]
local function findGroundY(rootPosition: Vector3, character: Model): number
	groundRayParams.FilterDescendantsInstances = { character, draggingModel }

	-- Start raycasting from above the player downward.
	local originY = rootPosition.Y + 50
	local rayStart = Vector3.new(rootPosition.X, originY, rootPosition.Z)
	local rayDir = Vector3.new(0, -130, 0)

	for _ = 1, 5 do
		local result = workspace:Raycast(rayStart, rayDir, groundRayParams)
		if not result then
			break
		end
		-- Check if we hit a pickup-able item (not real ground).
		local model = result.Instance:FindFirstAncestorWhichIsA("Model")
		if model then
			local hasResource = model:GetAttribute("Resource")
				or model:GetAttribute("PickupResource")
				or model:GetAttribute("ForageResource")
			if hasResource then
				-- Skip past this item and raycast again from below it.
				rayStart = Vector3.new(rootPosition.X, result.Position.Y - 0.5, rootPosition.Z)
				rayDir = Vector3.new(0, -(originY - result.Position.Y + 80), 0)
				continue
			end
		end
		-- Hit real ground.
		return result.Position.Y
	end
	return rootPosition.Y
end

--[[
    @summary  Move the invisible drag target to the current mouse position in 3D space.
]]
local function updateDragTarget()
	if not dragTarget or not dragTarget.Parent or not dragCameraDepth then
		return
	end

	-- Throttle: only process at ~30Hz. This is the FIRST check so we
	-- skip all expensive math and raycasting on the frames we skip.
	local now = os.clock()
	if now - lastDragTargetSent < 0.03 then
		return
	end

	local camera = workspace.CurrentCamera
	local character = localPlayer.Character
	local rootPart = character and character:FindFirstChild("HumanoidRootPart")
	if not camera or not rootPart or not rootPart:IsA("BasePart") then
		return
	end

	local mousePos = UserInputService:GetMouseLocation()
	local ray = camera:ViewportPointToRay(mousePos.X, mousePos.Y, 0)
	local rayDirection = ray.Direction.Unit
	local planeNormal = camera.CFrame.LookVector
	local denominator = rayDirection:Dot(planeNormal)
	if denominator <= 0.01 then
		return
	end

	local planePoint = camera.CFrame.Position + planeNormal * dragCameraDepth
	local distanceAlongRay = (planePoint - ray.Origin):Dot(planeNormal) / denominator
	local targetPos = ray.Origin + rayDirection * math.max(distanceAlongRay, DRAG_MIN_CAMERA_DEPTH)

	local rootPosition = rootPart.Position
	local maxHorizontalDistance = if draggingBodyPlayer
		then BODY_DRAG_MAX_HORIZONTAL_DISTANCE
		else ITEM_DRAG_MAX_HORIZONTAL_DISTANCE
	local horizontalOffset = Vector3.new(targetPos.X - rootPosition.X, 0, targetPos.Z - rootPosition.Z)
	if horizontalOffset.Magnitude > maxHorizontalDistance then
		horizontalOffset = horizontalOffset.Unit * maxHorizontalDistance
	end

	-- Refresh cached ground height periodically (not every frame).
	if not cachedGroundY or now - lastGroundRefresh >= DRAG_GROUND_REFRESH_INTERVAL then
		cachedGroundY = findGroundY(rootPosition, character)
		lastGroundRefresh = now
	end
	local groundY = cachedGroundY or rootPosition.Y

	targetPos = Vector3.new(
		rootPosition.X + horizontalOffset.X,
		math.clamp(
			targetPos.Y,
			math.max(groundY - 1, rootPosition.Y + DRAG_MIN_HEIGHT_FROM_ROOT),
			math.min(groundY + DRAG_MAX_HEIGHT_ABOVE_GROUND, rootPosition.Y + DRAG_MAX_HEIGHT_FROM_ROOT)
		),
		rootPosition.Z + horizontalOffset.Z
	)

	lastDragTargetSent = now

	if draggingBodyPlayer then
		if lifeService then
			lifeService.BodyDragTargetMoved:Fire(targetPos)
		end
	elseif inventoryService then
		inventoryService.DragTargetMoved:Fire(targetPos)
	end
end

--[[
    @summary  Per-frame hover check so items highlight as the cursor moves.
    @param    dt  number  -- frame delta
]]
local function updateHover(dt)
	if not gameStateController or not gameStateController:IsInGame() then
		if draggingModel then stopDrag() end
		clearHover()
		return
	end

	if draggingModel then
		if not draggingModel.Parent then
			stopDrag()
			clearHover()
			return
		end
		if draggingBodyPlayer then
			setHover(draggingModel, draggingBodyPlayer.DisplayName, "Release [LMB]")
		elseif draggingResourceName then
			setHover(draggingModel, draggingResourceName, "Release [LMB]")
		end
		updateDragTarget()
		return
	end

	if isMouseOverGui() then
		clearHover()
		return
	end
	local instance = getMouseRay()
	if not instance then
		clearHover()
		return
	end
	local body, bodyPlayer = findBodyModel(instance)
	if body and bodyPlayer and isInRange(body) then
		setHover(body, bodyPlayer.DisplayName, "[LMB] Lift / Drag Body")
		return
	end
	local model, resourceName = findPickupModel(instance)
	if model and resourceName then
		if isInRange(model) then
			setHover(model, resourceName, "[LMB] Drag | [F] Pickup")
		else
			setHover(model, resourceName, "Too far — get closer")
		end
	else
		clearHover()
	end
end

--[[
    @summary  Try to pick up the item the player is looking at.
    @param    model         Model   -- the hovered pickup model
    @param    resourceName  string  -- resource type on the model
    @returns  boolean  -- true if a remote was fired
]]
local function tryPickup(model: Model, resourceName: string): boolean
	local now = os.clock()
	if now - lastPickupTime < PICKUP_COOLDOWN then
		return false
	end

	if UserInputService:GetFocusedTextBox() then
		return false
	end

	if not isInRange(model) then
		return false
	end

	local fired = false

	if resourceName == "Wood" and harvestService then
		harvestService:RequestPickup(model)
		fired = true
	elseif resourceName == "Berries" or resourceName == "Mushrooms" then
		if forageService then
			forageService:RequestPickup(model)
			fired = true
		end
	elseif inventoryService then
		inventoryService:RequestPickup(model)
		fired = true
	end

	if fired then
		lastPickupTime = now
	end
	return fired
end

--[[
    @summary  Drop the oldest item the player is currently carrying.
]]
local function dropOne()
	local now = os.clock()
	if now - lastPickupTime < PICKUP_COOLDOWN then
		return
	end
	lastPickupTime = now

	if inventoryService then
		inventoryService:RequestDropOne()
	end
end

--[[
    @summary  Start dragging a world item with LMB.
    @param    model         Model
    @param    resourceName  string
    @returns  boolean
]]
local function startDrag(model: Model, resourceName: string): boolean
	if not isInRange(model) or not inventoryService then
		return false
	end

	-- ServicePromises is enabled, so RequestDragStart returns a Promise.
	-- Use :await() to get the synchronous boolean result.
	local promise = inventoryService:RequestDragStart(model)
	local ok, result = promise:await()
	if not ok or not result then
		return false
	end

	draggingModel = model
	draggingResourceName = resourceName

	local targetName = "DragTarget_" .. tostring(localPlayer.UserId)
	local target = workspace:WaitForChild(targetName, 8)
	if target and target:IsA("BasePart") then
		dragTarget = target
		local camera = workspace.CurrentCamera
		if not camera then
			stopDrag()
			return false
		end
		dragCameraDepth = math.clamp(
			(model:GetPivot().Position - camera.CFrame.Position):Dot(camera.CFrame.LookVector),
			DRAG_MIN_CAMERA_DEPTH,
			DRAG_MAX_CAMERA_DEPTH
		)
		updateDragTarget()
	else
		stopDrag()
		return false
	end
	return true
end

--[[
    @summary  Ask the server to begin dragging a teammate's downed body.
    @desc     On success, waits for the replicated BodyDragTarget part
              and hooks it into the local camera-driven drag loop.
    @param    model         Model   -- the body model under the cursor
    @param    targetPlayer  Player  -- the downed teammate
    @returns  boolean
]]
local function startBodyDrag(model: Model, targetPlayer: Player): boolean
	if not lifeService or not isInRange(model) then
		return false
	end
	local ok, result = lifeService:RequestBodyDragStart(targetPlayer):await()
	if not ok or not result then
		return false
	end
	draggingModel = model
	draggingBodyPlayer = targetPlayer
	draggingResourceName = nil

	local targetName = "BodyDragTarget_" .. tostring(localPlayer.UserId)
	local target = workspace:WaitForChild(targetName, 8)
	if target and target:IsA("BasePart") then
		dragTarget = target
		local camera = workspace.CurrentCamera
		if not camera then
			stopDrag()
			return false
		end
		dragCameraDepth = math.clamp(
			(model:GetPivot().Position - camera.CFrame.Position):Dot(camera.CFrame.LookVector),
			DRAG_MIN_CAMERA_DEPTH,
			DRAG_MAX_CAMERA_DEPTH
		)
		updateDragTarget()
	else
		stopDrag()
		return false
	end
	return true
end

--[[
    @summary  Handle keyboard input for the pickup/drop key.
    @param    input          InputObject
    @param    gameProcessed  boolean  -- ignored when the game consumed it
]]
local function onInputBegan(input: InputObject, gameProcessed: boolean)
	if gameProcessed then
		return
	end
	if not gameStateController or not gameStateController:IsInGame() then
		return
	end
	-- LMB drag start. Bodies do not require the Carry Bag and never enter inventory.
	if input.UserInputType == Enum.UserInputType.MouseButton1 then
		if isMouseOverGui() then
			return
		end
		if draggingModel then
			return
		end
		if UserInputService:GetFocusedTextBox() then
			return
		end

		local instance = getMouseRay()
		if not instance then
			return
		end

		local body, bodyPlayer = findBodyModel(instance)
		if body and bodyPlayer then
			startBodyDrag(body, bodyPlayer)
			return
		end
		local model, resourceName = findPickupModel(instance)
		if model and resourceName then
			startDrag(model, resourceName)
		end
		return
	end

	-- F key pickup/drop-one — server validates capacity.
	if input.KeyCode ~= PICKUP_KEY then
		return
	end
	if draggingModel then
		return
	end
	if isMouseOverGui() then
		return
	end

	local instance = getMouseRay()
	if not instance then
		dropOne()
		return
	end

	local model, resourceName = findPickupModel(instance)
	if not model or not resourceName then
		dropOne()
		return
	end

	local pickedUp = tryPickup(model, resourceName)
	if not pickedUp then
		-- A valid item is under the cursor but it could be out of range,
		-- on cooldown, or the remote failed.  Do not drop in those cases.
	end
end

--[[
    @summary  Release LMB drag.
    @param    input  InputObject
]]
local function onInputEnded(input: InputObject)
	if input.UserInputType == Enum.UserInputType.MouseButton1 then
		if draggingModel then
			stopDrag()
		end
	end
end

-- // INITIALIZATION // --

--[[
    @summary  Knit lifecycle start — resolves services and wires
              LifeStateChanged to stop drags when bodies are revived.
]]
function CarryController:KnitStart()
	if not ServerRole.IsGameServer() then return end
	harvestService = Knit.GetService("HarvestService")
	forageService = Knit.GetService("ForageService")
	inventoryService = Knit.GetService("InventoryService")
	lifeService = Knit.GetService("PlayerLifeService")
	gameStateController = Knit.GetController("GameStateController")

	print("[CarryController] KnitStart — IsGameServer:", ServerRole.IsGameServer(), "IsLobby:", ServerRole.IsLobby())

	lifeService.LifeStateChanged:Connect(function(payload)
		if typeof(payload) ~= "table" then return end
		if not draggingBodyPlayer then return end
		if payload.userId ~= draggingBodyPlayer.UserId and payload.userId ~= localPlayer.UserId then return end

		local state: string = payload.state
		if payload.userId == draggingBodyPlayer.UserId then
			if state ~= "Downed" and state ~= "Eliminated" then
				stopDrag()
			end
		else
			-- payload.userId == localPlayer.UserId
			if state ~= "Alive" then
				stopDrag()
			end
		end
	end)

	UserInputService.InputBegan:Connect(onInputBegan)
	UserInputService.InputEnded:Connect(onInputEnded)
	RunService.RenderStepped:Connect(updateHover)

end

--[[
    @summary  Expose drag/hover state so other controllers can be context-aware.
]]
function CarryController.IsDragging(): boolean
	return draggingModel ~= nil
end

--[[
    @summary  Returns the world-item model the cursor is hovering over, or nil.
    @returns  Model?
]]
function CarryController.GetHoveredModel(): Model?
	return hoveredModel
end

return CarryController
