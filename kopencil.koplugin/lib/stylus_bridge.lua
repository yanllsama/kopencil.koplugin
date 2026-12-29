--[[--
Zero-Patch Hardware Stylus Input Bridge for KOPencil (kopencil.koplugin) — Author: yanllsama.

Connects to KOReader's native stylus callback API (2026.07+) or attaches a safe
runtime filter on Input.handleTouchEv for older KOReader builds. Dominates ONLY
genuine stylus/eraser slots (never finger or palm), handles hardware eraser and
side-barrel button swapping, coordinate rotation, and optional signal reporting.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.stylus_bridge
--]]--

local DataStorage = require("datastorage")
local Device = require("device")
local Geo = require("lib/geometry")
local logger = require("logger")
local Screen = Device.screen

local floor = math.floor

local StylusBridge = {}
StylusBridge.__index = StylusBridge

local TOOL_SLOT_NIB        = 1
local TOOL_SLOT_ERASER     = 2
local TOOL_SLOT_SIDE_BTN   = 3

local ERASER_KEY_SET = {
    Eraser = true,
    StylusEraser = true,
    StylusTertiary = true,
}

local HIGHLIGHT_KEY_SET = {
    StylusHighlight = true,
    StylusPrimary = true,
    StylusSecondary = true,
}

function StylusBridge.new(owner)
    return setmetatable({
        owner = owner,
        active = false,
        native_registered = false,
        runtime_hooked = false,
        native_seen = false,
        _native_cb = nil,
        _last_pressure = nil,
        _orig_touch_for_pressure = nil,
        orig_handle_touch = nil,
        active_slots = {},
        key_eraser_down = false,
        key_highlight_down = false,
    }, StylusBridge)
end

function StylusBridge:getReportPath()
    return DataStorage:getDataDir() .. "/kopencil_input_report.txt"
end

function StylusBridge:logSignal(msg)
    local owner = self.owner
    if not (owner and owner.input_debug_mode) then return end
    local f = io.open(self:getReportPath(), "a")
    if f then
        f:write(os.date("%H:%M:%S ") .. tostring(msg) .. "\n")
        f:close()
    end
end

function StylusBridge:toScreenXY(raw_x, raw_y)
    if Device.isAndroid and Device:isAndroid() then
        return floor((raw_x or 0) + 0.5), floor((raw_y or 0) + 0.5)
    end
    local orient = (Screen.getTouchRotation and Screen:getTouchRotation())
        or (Screen.getRotationMode and Screen:getRotationMode())
        or 0
    return Geo.mapDigitizerToScreen(raw_x, raw_y, orient, Screen:getWidth(), Screen:getHeight())
end

function StylusBridge:classifySlot(slot)
    if type(slot) ~= "table" then return nil end
    local sid = slot.slot or 0
    local tool = slot.tool
    if tool == TOOL_SLOT_NIB or tool == TOOL_SLOT_ERASER or tool == TOOL_SLOT_SIDE_BTN then
        return tool
    end
    local Input = Device.input
    if Input and Input.pen_slot ~= nil and sid == Input.pen_slot then
        return TOOL_SLOT_NIB
    end
    return self.active_slots[sid]
end

--- Resolve effective stylus role: "eraser", "highlight", or "nib".
function StylusBridge:resolveRole(slot_tool)
    local owner = self.owner
    local swap = owner and owner.swap_eraser_and_highlighter

    local raw_eraser = (slot_tool == TOOL_SLOT_ERASER) or self.key_eraser_down
    local raw_side   = (slot_tool == TOOL_SLOT_SIDE_BTN) or self.key_highlight_down

    if raw_eraser then
        return swap and "highlight" or "eraser"
    end
    if raw_side then
        return swap and "eraser" or "highlight"
    end
    return "nib"
end

function StylusBridge:resetButtons()
    self.key_eraser_down = false
    self.key_highlight_down = false
    self.active_slots = {}
end

function StylusBridge:onHardwareKeyPress(key_str)
    local owner = self.owner
    if not (owner and owner:isEnabled()) then return false end
    if owner:isOverlayActive() then return false end

    local is_eraser_key = ERASER_KEY_SET[key_str]
    local is_hl_key = HIGHLIGHT_KEY_SET[key_str]
    if not (is_eraser_key or is_hl_key) then return false end

    self:logSignal("KEY_DOWN " .. tostring(key_str))
    if is_eraser_key then
        self.key_eraser_down = true
    elseif is_hl_key then
        self.key_highlight_down = true
    end
    return true
end

function StylusBridge:onHardwareKeyRelease(key_str)
    local owner = self.owner
    if not (owner and owner:isEnabled()) then return false end

    local is_eraser_key = ERASER_KEY_SET[key_str]
    local is_hl_key = HIGHLIGHT_KEY_SET[key_str]
    if not (is_eraser_key or is_hl_key) then return false end

    self:logSignal("KEY_UP " .. tostring(key_str))
    if is_eraser_key then
        self.key_eraser_down = false
    elseif is_hl_key then
        self.key_highlight_down = false
    end
    owner:onHardwareModifierReleased()
    return true
end

function StylusBridge:dispatchSlot(slot)
    local owner = self.owner
    if not (owner and owner:isEnabled()) then return false end
    if type(slot) ~= "table" then return false end

    local sid = slot.slot or 0
    local slot_tool = self:classifySlot(slot)
    if not slot_tool then return false end

    local is_down = (slot.id ~= nil and slot.id >= 0)
    local sx, sy = self:toScreenXY(slot.x or owner._last_pen_x or 0, slot.y or owner._last_pen_y or 0)

    if is_down then
        self.active_slots[sid] = slot_tool
    else
        self.active_slots[sid] = nil
    end

    -- Handle active stylus press on the corner quick-access icon
    if owner._qt_stylus_active then
        return owner:handleQuickTriggerStylus(is_down)
    end

    -- If a stroke/erase/highlight is NOT currently active, let overlays handle taps
    -- and capture corner quick-access icon taps directly for reliable stylus response!
    if not owner:isStylusSessionActive() then
        if not is_down then
            -- Dominate stylus hover frames (id == -1) when no overlay is active
            -- so Elan/Kobo hover packets never pollute KOReader's GestureDetector.
            if not owner:isOverlayActive(sx, sy) then
                return true
            end
            return false
        end
        if owner:isOverlayActive(sx, sy) then
            return false
        end
        if owner:isPointInQuickTrigger(sx, sy) then
            return owner:handleQuickTriggerStylus(true)
        end
    end

    local role = self:resolveRole(slot_tool)
    if owner.input_debug_mode then
        self:logSignal(string.format("SLOT sid=%d id=%s tool=%d role=%s xy=(%d,%d)",
            sid, tostring(slot.id), slot_tool, role, sx, sy))
    end

    local p_val = slot.pressure
    if (p_val == nil or p_val == 0) and is_down then
        p_val = self._last_pressure
    elseif not is_down then
        self._last_pressure = nil
    end

    return owner:processStylusSample(is_down, sx, sy, role, p_val)
end

function StylusBridge:attach()
    if self.active then return true end
    local Input = Device.input
    if not Input then return false end

    local bridge = self
    local is_android = (Device.isAndroid and Device:isAndroid()) and true or false

    if is_android and type(Input.event_map) == "table" then
        Input.event_map[311] = Input.event_map[311] or "StylusPrimary"
        Input.event_map[312] = Input.event_map[312] or "StylusSecondary"
        Input.event_map[313] = Input.event_map[313] or "StylusTertiary"
        Input.event_map[314] = Input.event_map[314] or "Eraser"
        Input.event_map[331] = Input.event_map[331] or "StylusPrimary"
        Input.event_map[332] = Input.event_map[332] or "StylusSecondary"
    end

    -- Path 1: Native KOReader 2026.07+ stylus callback
    if type(Input.registerStylusCallback) == "function" then
        if Input.stylus_callback and Input.stylus_callback ~= self._native_cb then
            logger.warn("KOPencil: overriding an existing stylus_callback (another stylus plugin may be active)")
        end
        self._native_cb = function(_inp, slot)
            bridge.native_seen = true
            return bridge:dispatchSlot(slot)
        end
        Input:registerStylusCallback(self._native_cb)
        self.native_registered = true
        self.active = true
        -- Lightweight pressure tap via KOReader's official EventAdjustHook (never bypassed
        -- by inhibitInput) plus handleTouchEv fallback. Captures ABS_MT_PRESSURE (58) / ABS_PRESSURE (24).
        if type(Input.registerEventAdjustHook) == "function" and not self._pressure_hook_registered then
            local p_code = Input.pressure_event or 58
            self._pressure_hook_registered = true
            Input:registerEventAdjustHook(function(_inp, ev)
                if ev and ev.type == 3 and (ev.code == p_code or ev.code == 58 or ev.code == 24) then
                    bridge._last_pressure = tonumber(ev.value)
                end
            end)
        elseif type(Input.handleTouchEv) == "function" and not self._orig_touch_for_pressure then
            local p_code = Input.pressure_event or 58
            self._orig_touch_for_pressure = Input.handleTouchEv
            local orig_p = self._orig_touch_for_pressure
            Input.handleTouchEv = function(inp, ev)
                if ev and ev.type == 3 and (ev.code == p_code or ev.code == 58 or ev.code == 24) then
                    bridge._last_pressure = tonumber(ev.value)
                end
                return orig_p(inp, ev)
            end
        end
        logger.info("KOPencil: attached native stylus callback")
        if not is_android then
            return true
        end
    end

    -- Path 2: Runtime Input.handleTouchEv filter for pre-2026.07 builds
    if type(Input.handleTouchEv) == "function" then
        self.orig_handle_touch = Input.handleTouchEv
        local orig_fn = self.orig_handle_touch
        Input.handleTouchEv = function(inp, ev)
            if not bridge.native_seen and ev and ev.type == 0 and ev.code == 0
                    and inp.MTSlots and #inp.MTSlots > 0 then
                local remove_list = nil
                for i = 1, #inp.MTSlots do
                    local slot = inp.MTSlots[i]
                    if bridge:classifySlot(slot) then
                        local ok, dominated = pcall(bridge.dispatchSlot, bridge, slot)
                        if ok and dominated then
                            remove_list = remove_list or {}
                            remove_list[#remove_list + 1] = i
                        end
                    end
                end
                if remove_list then
                    for i = #remove_list, 1, -1 do
                        table.remove(inp.MTSlots, remove_list[i])
                    end
                end
            end
            return orig_fn(inp, ev)
        end
        self.runtime_hooked = true
        self.active = true
        logger.info("KOPencil: attached runtime stylus touch filter")
    end

    return self.active
end

function StylusBridge:ensureAttached()
    local Input = Device.input
    if not Input then return false end
    if not self.active then
        return self:attach()
    end
    if self.native_registered and type(Input.registerStylusCallback) == "function"
            and self._native_cb and Input.stylus_callback ~= self._native_cb then
        logger.warn("KOPencil: stylus_callback was overwritten; re-attaching")
        Input:registerStylusCallback(self._native_cb)
    end
    return true
end

function StylusBridge:detach()
    if not self.active then return end
    local Input = Device.input
    if self._orig_touch_for_pressure and Input then
        Input.handleTouchEv = self._orig_touch_for_pressure
        self._orig_touch_for_pressure = nil
    end
    self._last_pressure = nil
    if self.runtime_hooked and Input and self.orig_handle_touch then
        Input.handleTouchEv = self.orig_handle_touch
        self.orig_handle_touch = nil
        self.runtime_hooked = false
    end
    if self.native_registered and Input and type(Input.unregisterStylusCallback) == "function" then
        if not self._native_cb or Input.stylus_callback == self._native_cb then
            pcall(Input.unregisterStylusCallback, Input)
        end
        self.native_registered = false
    end
    self._native_cb = nil
    self.active = false
    self.native_seen = false
    self:resetButtons()
    logger.info("KOPencil: detached stylus bridge")
end

return StylusBridge
