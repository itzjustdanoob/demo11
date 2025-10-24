--[[
    Dash Module
    ------------
    This module handles character dash mechanics in combat, including:
    - Forward and backward dashes
    - Side dashes (left/right)
    - Visual effects (smoke, highlight, blur)
    - Health-based dash cancellation

    Required Modules:
    - RockModule: handles rock/smoke effects
    - Utility: hitbox creation, limb trails, etc.
    - CameraShaker: handles camera shake

]]


local DashController = {}
DashController.__index = DashController

-- ============================================================================
-- DEPENDENCIES & SERVICES
-- ============================================================================

local CollectionService = game:GetService("CollectionService")
local TweenService = game:GetService("TweenService")
local Debris = game:GetService("Debris")
local RunService = game:GetService("RunService")
local Lighting = game:GetService("Lighting")

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")

-- Module dependencies
local RockModule = require(ReplicatedStorage.Modules.RockModule)
local Utility = require(ReplicatedStorage.Modules.Utility)
-- CameraShaker is now unused

-- CONSTANTS & CONFIGURATION

-- Dash velocity configurations for different dash types
local DASH_CONFIG = {
    Front = {
        InitialVelocity = 120,
        Deceleration = 7,
        MinVelocity = 7,
        Duration = 0.7669730000197887,
        CancelWindow = 0.4375
    },
    Backward = {
        InitialVelocity = 100,
        SecondPhaseVelocity = 80,
        Deceleration = 7.5,
        Duration = 0.5,
        CancelWindow = 0.4375
    },
    Side = {
        InitialVelocity = 100,
        Deceleration = 7.5,
        Duration = 0.3,
        CancelWindow = 0.4375
    }
}

-- Visual effects configuration
local VFX_CONFIG = {
    HighlightDuration = 0.75,
    BlurSize = 14,
    BlurDuration = 0.5,
    SmokePollRate = 0.075,
    TrailDuration = 0.6
}

-- Hitbox configuration for front dash (now just a generic hit check)
local HITBOX_CONFIG = {
    Size = Vector3.new(5.899, 6, 6.051),
    Transparency = 1,
    Lifetime = 0.7
}

-- PRIVATE HELPER FUNCTIONS

--[[
    Creates a managed connection that auto-disconnects when the instance is destroyed
    Prevents memory leaks from orphaned connections
    
    @param instance Instance - The instance to monitor
    @param connection RBXScriptConnection - The connection to manage
    @return RBXScriptConnection - The managed connection
]]
local function createManagedConnection(instance, connection)
    local cleanupConnection
    cleanupConnection = instance.AncestryChanged:Connect(function()
        if not instance.Parent then
            connection:Disconnect()
            cleanupConnection:Disconnect()
        end
    end)
    return connection
end

--[[
    Creates raycast parameters for terrain/map detection
    Uses whitelist filtering for performance optimization
    
    @param includeInstances table - Instances to include in raycast
    @return RaycastParams
]]
local function createMapRaycastParams(includeInstances)
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Include
    params.FilterDescendantsInstances = includeInstances or {Workspace.Map}
    return params
end

--[[
    Creates a reusable tween for instances
    Implements object pooling pattern to reduce garbage collection
    
    @param instance Instance - Target instance
    @param tweenInfo TweenInfo - Tween configuration
    @param properties table - Properties to tween
    @return Tween
]]
local function createTween(instance, tweenInfo, properties)
    local tween = TweenService:Create(instance, tweenInfo, properties)
    tween:Play()
    return tween
end

-- VISUAL EFFECTS CLASS

--[[
    VFXManager: Handles all visual effects for dash system
    Centralizes VFX logic to maintain DRY principles and improve maintainability
]]
local VFXManager = {}
VFXManager.__index = VFXManager

function VFXManager.new()
    local self = setmetatable({}, VFXManager)
    return self
end

--[[
    Creates a highlight effect on character with fade-out animation
    Uses TweenService for smooth interpolation
    
    @param character Model - The character model to highlight
    @param duration number - Duration of the effect
]]
function VFXManager:createHighlight(character, duration)
    local highlight = Instance.new('Highlight')
    highlight.FillColor = Color3.fromRGB(255, 255, 255)
    highlight.OutlineColor = Color3.fromRGB(0, 0, 0)
    highlight.FillTransparency = 0
    highlight.OutlineTransparency = 0
    highlight.Parent = character

    createTween(highlight, TweenInfo.new(duration), {
        FillTransparency = 1,
        OutlineTransparency = 1
    })

    Debris:AddItem(highlight, duration)
end

--[[
    Creates ground smoke particles based on terrain color
    Uses raycasting to detect ground material and adapt particle colors
    
    @param rootPart BasePart - Character's root part for positioning
    @param raycastParams RaycastParams - Parameters for ground detection
]]
function VFXManager:createGroundSmoke(rootPart, raycastParams)
    local smokePart = ReplicatedStorage.Assets.Effects.Combat.SmokePart:Clone()
    smokePart.Parent = Workspace.Debris
    smokePart.CFrame = rootPart.CFrame * CFrame.new(0, -1.5, 0)

    -- Raycast to find ground and match particle color to terrain
    local rayResult = Workspace:Raycast(
        smokePart.Position,
        Vector3.new(0, -2.5, 0),
        raycastParams
    )

    if rayResult then
        smokePart.Position = rayResult.Position

        -- Iterate through particle emitters and set color to match ground
        for _, particle in pairs(smokePart:GetDescendants()) do
            if particle:IsA("ParticleEmitter") then
                particle.Color = ColorSequence.new(rayResult.Instance.Color)
                particle:Emit()
            end
        end

        Debris:AddItem(smokePart, 2)
    else
        smokePart:Destroy()
    end
end

--[[
    Creates a shockwave ring effect for front dash
    Uses size and transparency tweening for impact visualization
    
    @param rootPart BasePart - Origin point for the shockwave
]]
function VFXManager:createDashShockwave(rootPart)
    local ring = ReplicatedStorage.Assets.Effects.Combat.DashShockwave:Clone()
    ring.CFrame = rootPart.CFrame * CFrame.new(0, 0, 1)
    ring.CFrame = ring.CFrame * CFrame.Angles(math.rad(90), 0, 0)
    ring.Parent = Workspace.Debris

    createTween(ring, TweenInfo.new(0.25, Enum.EasingStyle.Quad), {
        Size = Vector3.new(8, 0.75, 8),
        Transparency = 1,
        CFrame = ring.CFrame * CFrame.new(0, 0, -1)
    })

    Debris:AddItem(ring, 0.3)
end


-- HITBOX DETECTION CLASS

--[[
    HitboxDetector: Manages collision detection for dash attacks
]]
local HitboxDetector = {}
HitboxDetector.__index = HitboxDetector

function HitboxDetector.new(character, rootPart, config)
    local self = setmetatable({}, HitboxDetector)

    self.character = character
    self.rootPart = rootPart
    self.config = config
    self.hitTargets = {} -- Track what we hit
    self.connection = nil
    self.hitbox = nil

    return self
end

--[[
    Initializes the hitbox and starts detection
    Creates a physical hitbox part welded to the character
]]
function HitboxDetector:start()
    -- Create hitbox using utility module
    local presets = Utility.CreateHitbox({
        Character = self.character,
        Transparency = HITBOX_CONFIG.Transparency,
        cFrame = self.rootPart.CFrame * CFrame.new(
            0, 0,
            (1 + (HITBOX_CONFIG.Size.Z / 2) * -1)
        )
    })

    self.hitbox = presets.Hitbox

    -- Using OverlapParams for GetPartsInPart (More robust than RaycastParams)
    self.overlapParams = OverlapParams.new()
    self.overlapParams.FilterType = Enum.RaycastFilterType.Exclude
    self.overlapParams.FilterDescendantsInstances = {Workspace.Map, self.character}

    -- Weld hitbox to root part for movement synchronization
    local weld = Instance.new("WeldConstraint")
    weld.Part0 = self.hitbox
    weld.Part1 = self.rootPart
    weld.Parent = self.hitbox

    Debris:AddItem(self.hitbox, HITBOX_CONFIG.Lifetime)

    -- Start detection loop
    self:startDetection()
end

--[[
    Runs the hitbox detection loop using spatial queries
    Uses GetPartsInPart for efficient collision detection
]]
function HitboxDetector:startDetection()
    self.connection = RunService.Heartbeat:Connect(function()
        if not self.hitbox or not self.hitbox.Parent then
            self:stop()
            return
        end

        -- Spatial query to find overlapping parts
        local partsFound = Workspace:GetPartsInPart(self.hitbox, self.overlapParams)

        if #partsFound > 0 then
            self:processHits(partsFound)
        end
    end)
end

--[[
    Processes detected parts and handles hit logic    
    @param parts table - Array of BaseParts detected in hitbox
]]
function HitboxDetector:processHits(parts)
    for _, part in pairs(parts) do
        local enemy = part.Parent
        if not enemy then continue end

        local enemyHumanoid = enemy:FindFirstChildWhichIsA("Humanoid")

        -- Validate enemy state and check if already hit
        if enemyHumanoid
            and enemyHumanoid:GetState() ~= Enum.HumanoidStateType.Dead
            and not table.find(self.hitTargets, enemy)
        then
            table.insert(self.hitTargets, enemy)

            -- Trigger generic hit/damage event (simplified example)
            ReplicatedStorage.Remotes.Combat:FireServer("DashHit", enemy)
        end
    end
end


--[[
    Stops hitbox detection and cleans up resources
    Implements proper cleanup to prevent memory leaks
]]
function HitboxDetector:stop()
    if self.connection then
        self.connection:Disconnect()
        self.connection = nil
    end

    if self.hitbox then
        self.hitbox:Destroy()
        self.hitbox = nil
    end
end

-- ============================================================================
-- DASH STATE MANAGER
-- ============================================================================

--[[
    DashState: Manages dash execution state and cancellation
    Implements state pattern for clean dash lifecycle management
]]
local DashState = {}
DashState.__index = DashState

function DashState.new(character, config)
    local self = setmetatable({}, DashState)

    self.character = character
    self.humanoid = character:FindFirstChildWhichIsA("Humanoid")
    self.config = config

    self.canceled = false
    self.initialHealth = self.humanoid.Health
    self.startTime = os.clock()
    self.healthConnection = nil

    return self
end

--[[
    Sets up health-based cancellation monitoring
    Cancels dash if character takes damage within cancel window
]]
function DashState:setupCancellation()
    self.healthConnection = self.humanoid.HealthChanged:Connect(function(newHealth)
        local timeSinceStart = os.clock() - self.startTime

        if self.initialHealth > newHealth
            and timeSinceStart < self.config.CancelWindow
        then
            self:cancel()
        end
    end)
end

--[[
    Cancels the dash state and stops all associated animations/physics
    
    @param animationTrack AnimationTrack - The dash animation to stop
    @param bodyVelocity BodyVelocity - The velocity constraint to remove
]]
function DashState:cancel(animationTrack, bodyVelocity)
    self.canceled = true

    if animationTrack then
        animationTrack:Stop()
    end

    if bodyVelocity then
        bodyVelocity:Destroy()
    end

    self:cleanup()
end

--[[
    Checks if dash health conditions are violated
    @return boolean - True if health dropped below initial
]]
function DashState:isHealthBroken()
    return self.humanoid.Health < self.initialHealth
end

--[[
    Cleans up connections to prevent memory leaks
]]
function DashState:cleanup()
    if self.healthConnection then
        self.healthConnection:Disconnect()
        self.healthConnection = nil
    end
end

-- ============================================================================
-- MAIN DASH CONTROLLER
-- ============================================================================

function DashController.new()
    local self = setmetatable({}, DashController)
    self.vfxManager = VFXManager.new()
    return self
end

--[[
    Executes a front or backward dash with full VFX and physics
    
    @param data table - Configuration containing:
        - Char: Character model
        - Dir: Direction ("Front" or "Backward")
        - Anim: Animation track
]]
function DashController:executeDash(data)
    local character = data.Char
    local direction = data.Dir
    local animation = data.Anim
    local rootPart = character.HumanoidRootPart
    local humanoid = character:FindFirstChildWhichIsA("Humanoid")

    local config = DASH_CONFIG[direction]
    local state = DashState.new(character, config)

    -- Adjust animation speed for backward dashes
    if direction == "Backward" then
        animation:AdjustSpeed(1.2)
    end

    -- Setup front dash hitbox detection
    local hitboxDetector = nil
    if direction == "Front" then
        hitboxDetector = HitboxDetector.new(character, rootPart, config)
        hitboxDetector:start()

        -- Link state cancellation to hitbox cleanup
        local cleanupConnection
        cleanupConnection = state.humanoid.AncestryChanged:Connect(function()
            if not state.humanoid.Parent or state.canceled then
                hitboxDetector:stop()
                cleanupConnection:Disconnect()
            end
        end)
    end

    -- Create physics constraint for dash movement
    local bodyVelocity = Instance.new("BodyVelocity")
    bodyVelocity.MaxForce = Vector3.new(30000, 0, 30000)
    bodyVelocity.Parent = rootPart

    state:setupCancellation()

    -- Setup VFX loop
    self:startDashVFXLoop(character, rootPart, state, config.Duration)

    -- Handle animation markers
    self:setupAnimationMarkers(animation, character, humanoid)

    -- Execute direction-specific dash physics
    if direction == "Front" then
        self:executeFrontDash(rootPart, bodyVelocity, state, config, animation, character)
    elseif direction == "Backward" then
        self:executeBackwardDash(rootPart, bodyVelocity, state, config, animation, character)
    end

    -- Final cleanup after physics execution (now handled inside dash functions)
    state:cleanup()

    -- Fire completion remote only after physics is done
    if not state.canceled then
        task.defer(ReplicatedStorage.Remotes.Combat.FireServer, ReplicatedStorage.Remotes.Combat, "DashComplete", direction)
    end
end

--[[
    Handles front dash physics with velocity decay
]]
function DashController:executeFrontDash(rootPart, bodyVelocity, state, config, animation, character)
    if state.canceled then return end

    -- Create visual effects
    self.vfxManager:createDashShockwave(rootPart)
    Utility.LimbTrail(character["Right Arm"], VFX_CONFIG.TrailDuration)

    local velocity = config.InitialVelocity
    bodyVelocity.Velocity = rootPart.CFrame.LookVector * velocity

    -- Velocity decay loop with variable deceleration
    repeat
        if state.canceled then
            velocity = 0
            break
        end

        -- Apply deceleration based on current velocity
        if velocity < config.MinVelocity then
            velocity -= 1
        else
            velocity -= config.Deceleration
        end

        task.wait(0.025)
        bodyVelocity.Velocity = rootPart.CFrame.LookVector * velocity
    until velocity <= 0 or state:isHealthBroken()

    -- Cleanup physics immediately upon completion
    bodyVelocity:Destroy()
    if not state.canceled then
        animation:Stop()
    end
end

--[[
    Handles backward dash physics with two-phase velocity
]]
function DashController:executeBackwardDash(rootPart, bodyVelocity, state, config, animation, character)
    -- Create limb trails for both arms
    Utility.LimbTrail(character["Right Arm"], 0.5)
    Utility.LimbTrail(character["Left Arm"], 0.5)

    local velocity = config.InitialVelocity
    bodyVelocity.Velocity = rootPart.CFrame.LookVector * -velocity

    -- Setup animation marker for velocity change
    animation:GetMarkerReachedSignal("dashAgain"):Connect(function()
        velocity = config.SecondPhaseVelocity
    end)

    -- Constant deceleration loop
    repeat
        if state.canceled then
            velocity = 0
            break
        end

        task.wait(0.025)
        velocity -= config.Deceleration
        bodyVelocity.Velocity = rootPart.CFrame.LookVector * -velocity
    until velocity <= 0 or state:isHealthBroken()

    -- Cleanup physics immediately upon completion
    bodyVelocity:Destroy()
    if not state.canceled then
        animation:Stop()
    end
end

--[[
    Executes side dash (left or right)
    
    @param data table - Configuration containing:
        - Char: Character model
        - Dir: Direction ("Left" or "Right")
        - Anim: Animation track
]]
function DashController:executeSideDash(data)
    local character = data.Char
    local direction = data.Dir
    local animation = data.Anim
    local rootPart = character.HumanoidRootPart
    local humanoid = character:FindFirstChildWhichIsA("Humanoid")

    local config = DASH_CONFIG.Side
    local state = DashState.new(character, config)

    -- Create limb trails
    Utility.LimbTrail(character["Right Arm"], 0.5)
    Utility.LimbTrail(character["Left Arm"], 0.5)

    -- Setup physics
    local bodyVelocity = Instance.new("BodyVelocity")
    bodyVelocity.MaxForce = Vector3.new(30000, 0, 30000)
    bodyVelocity.Parent = rootPart

    state:setupCancellation()

    -- Start VFX loop
    self:startDashVFXLoop(character, rootPart, state, config.Duration)

    -- Auto-rotate restoration
    local autoRotateConnection
    autoRotateConnection = animation.Stopped:Connect(function()
        humanoid.AutoRotate = true
        autoRotateConnection:Disconnect()
    end)

    local velocity = config.InitialVelocity
    local directionMultiplier = (direction == "Left") and -1 or 1

    bodyVelocity.Velocity = rootPart.CFrame.RightVector * (velocity * directionMultiplier)

    -- Velocity decay
    repeat
        if state.canceled then
            velocity = 0
            break
        end

        task.wait(0.025)
        velocity -= config.Deceleration
        bodyVelocity.Velocity = rootPart.CFrame.RightVector * (velocity * directionMultiplier)
    until velocity <= 0 or state:isHealthBroken()

    -- Cleanup
    bodyVelocity:Destroy()
    if not state.canceled then
        animation:Stop()
    end
    state:cleanup()

    -- Fire completion remote
    task.defer(ReplicatedStorage.Remotes.Combat.FireServer, ReplicatedStorage.Remotes.Combat, "DashComplete", direction)
end

--[[
    Starts the visual effects loop for dash (highlight, smoke, rocks)
    Runs concurrently with dash physics
    
    @param character Model - Character model
    @param rootPart BasePart - Character's root part
    @param state DashState - Current dash state
    @param duration number - Duration of the effect loop
]]
function DashController:startDashVFXLoop(character, rootPart, state, duration)
    task.defer(function()
        self.vfxManager:createHighlight(character, VFX_CONFIG.HighlightDuration)

        local startTime = os.clock()
        local rayParams = createMapRaycastParams()

        repeat
            task.wait(VFX_CONFIG.SmokePollRate)

            if state.canceled then break end

            -- Ground smoke particles
            self.vfxManager:createGroundSmoke(rootPart, rayParams)

            -- Rock debris
            RockModule.SideRock2(
                rootPart.CFrame,
                rootPart.CFrame.UpVector * -5,
                2, 0.75, 1.5
            )
        until (os.clock() - startTime) > duration or state:isHealthBroken()
    end)
end

--[[
    Sets up animation marker listeners for special events
    
    @param animation AnimationTrack - The animation track
    @param character Model - Character model
    @param humanoid Humanoid - Character's humanoid
]]
function DashController:setupAnimationMarkers(animation, character, humanoid)
    -- Freeze marker for cinematic pause
    animation:GetMarkerReachedSignal("Freeze"):Connect(function()
        animation:AdjustSpeed(0)
        task.wait(0.3)
        animation:AdjustSpeed(1)
    end)

    -- Auto-rotate restoration on animation stop
    animation.Stopped:Connect(function()
        humanoid.AutoRotate = true
    end)
end

-- Removed DashController:executeWallCombo

-- ============================================================================
-- PUBLIC API
-- ============================================================================

--[[
    Public API for executing dashes (maintains backward compatibility)
    
    @param data table - Dash configuration
]]
function DashController.Dash(data)
    local controller = DashController.new()
    controller:executeDash(data)
end

--[[
    Public API for executing side dashes
    
    @param data table - Side dash configuration
]]
function DashController.sideDash(data)
    local controller = DashController.new()
    controller:executeSideDash(data)
end

return DashController
