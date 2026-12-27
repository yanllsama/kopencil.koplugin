--[[--
Smooth E-Ink Slider Widget for KOPencil (kopencil.koplugin) — Author: yanllsama.

Uses direct raw-touch frame interception (zero GestureDetector deadzone or hold delay),
20ms/28ms fast-waveform tight dirty-region pacing, and strict start-inside-slider
isolation so dragging a parent floating panel across the slider never alters its value.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.slider
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local Math = require("optmath")
local Time = require("ui/time")
local UIManager = require("ui/uimanager")
local Screen = Device.screen

local floor, ceil, min, max, abs, sqrt = math.floor, math.ceil, math.min, math.max, math.abs, math.sqrt

local LIVE_FAST_MS = 20
local LIVE_TAIL_MS = 28

local S1  = max(1, Screen:scaleBySize(1))
local S2  = Screen:scaleBySize(2)
local S6  = Screen:scaleBySize(6)
local S8  = Screen:scaleBySize(8)
local S24 = Screen:scaleBySize(24)

local function nowMs()
    return Time.to_ms(Time.now())
end

local _pill_insets_cache = {}
local function getPillInsets(ph)
    local cached = _pill_insets_cache[ph]
    if cached then return cached end
    local r = ph * 0.5
    cached = {}
    for row = 0, ph - 1 do
        local dy = (row + 0.5) - r
        if abs(dy) < r then
            cached[row] = ceil(r - sqrt(r * r - dy * dy))
        else
            cached[row] = 0
        end
    end
    _pill_insets_cache[ph] = cached
    return cached
end

local _circle_half_cache = {}
local function getCircleHalfWidths(r)
    local cached = _circle_half_cache[r]
    if cached then return cached end
    cached = {}
    for row = -r, r do
        cached[row] = floor(sqrt(r * r - row * row) + 0.5)
    end
    _circle_half_cache[r] = cached
    return cached
end

local function paintPill(bb, px, py, pw, ph, color)
    if pw <= 0 or ph <= 0 then return end
    if pw >= ph then
        local insets = getPillInsets(ph)
        for row = 0, ph - 1 do
            local inset = insets[row] or 0
            local rw = pw - 2 * inset
            if rw > 0 then
                bb:paintRect(px + inset, py + row, rw, 1, color)
            end
        end
    else
        local r = pw * 0.5
        for row = 0, ph - 1 do
            local dy = (row + 0.5) - ph * 0.5
            local inset = 0
            if abs(dy) < r then
                inset = ceil(r - sqrt(r * r - dy * dy))
            end
            local rw = pw - 2 * inset
            if rw > 0 then
                bb:paintRect(px + inset, py + row, rw, 1, color)
            end
        end
    end
end

local function paintCircle(bb, cx, cy, r, color)
    if r <= 0 then return end
    local half_widths = getCircleHalfWidths(r)
    for row = -r, r do
        local half = half_widths[row]
        if half and half > 0 then
            bb:paintRect(cx - half, cy + row, half * 2, 1, color)
        end
    end
end

local function rawToScreenXY(tev)
    local x, y = tev.x, tev.y
    if not (x and y) then return nil, nil end
    local rot = Screen.getTouchRotation and Screen:getTouchRotation()
             or (Screen.getRotationMode and Screen:getRotationMode())
             or 0
    if rot == Screen.DEVICE_ROTATED_CLOCKWISE then
        x, y = Screen:getWidth() - y, x
    elseif rot == Screen.DEVICE_ROTATED_UPSIDE_DOWN then
        x, y = Screen:getWidth() - x, Screen:getHeight() - y
    elseif rot == Screen.DEVICE_ROTATED_COUNTER_CLOCKWISE then
        x, y = y, Screen:getHeight() - x
    end
    return x, y
end

local function isTopWindow(widget)
    local stack = UIManager._window_stack
    if not stack or #stack == 0 then return true end
    local parent = widget.show_parent or widget
    for i = #stack, 1, -1 do
        local w = stack[i] and stack[i].widget
        if w and not w.invisible then
            if w == widget or w == parent then
                return true
            end
            if w.modal ~= false then
                return false
            end
        end
    end
    return false
end

local SliderWidget = InputContainer:extend{
    width = 300,
    height = 30,
    min_val = 1,
    max_val = 15,
    value = 3,
    callback = nil,
    show_parent = nil,
    fill_color = nil,
    track_color = nil,
    knob_color = nil,
    knob_bg_color = nil,
    value_label = nil,
    value_box = nil,
    value_format = nil,
    is_drag_blocked = nil,
}

function SliderWidget:init()
    -- Pure black-on-white e-ink palette (matches NeoSlider: zero A2 fast-mode dithering/dashes!)
    self.fill_color    = self.fill_color    or Blitbuffer.COLOR_BLACK
    self.track_color   = self.track_color   or Blitbuffer.COLOR_BLACK
    self.knob_color    = self.knob_color    or Blitbuffer.COLOR_BLACK
    self.knob_bg_color = self.knob_bg_color or Blitbuffer.COLOR_WHITE
    self.knob_radius   = max(6, floor(self.height * 0.45))
    self.track_height  = max(S1, floor(self.height * 0.08))
    self.fill_height   = max(S6, floor(self.height * 0.24))
    self._hit_pad_x    = S2
    self._hit_pad_y    = S8
    self.dimen         = Geom:new{ w = self.width, h = self.height }
    self.value         = max(self.min_val, min(self.max_val, Math.round(self.value or self.min_val)))
    self._painted_value = self.value
    self._dirty_min_val = self.value
    self._dirty_max_val = self.value
    self._dragging      = false
    self._grab_offset_x = nil
    self._disposed      = false
    self._tail_scheduled = false
    self._settle_scheduled = false
    self._pending_mode  = "fast"
    self._last_fast_ms  = nil
    self._last_label_str = self.value_format and self.value_format(self.value) or tostring(self.value)

    self._tail_cb = function()
        self:_paintNow(self._pending_mode)
    end
    self._settle_cb = function()
        self._settle_scheduled = false
        if not self._disposed and not self._dragging then
            self:_paintNow("ui")
        end
    end

    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } },
        Pan = { GestureRange:new{ ges = "pan", range = function() return self.dimen end } },
        PanRelease = { GestureRange:new{ ges = "pan_release", range = function() return self.dimen end } },
        Swipe = { GestureRange:new{ ges = "swipe", range = function() return self.dimen end } },
        MultiSwipe = { GestureRange:new{ ges = "multiswipe", range = function() return self.dimen end } },
    }
end

function SliderWidget:dispose()
    self._disposed = true
    self._dragging = false
    if self._tail_scheduled then
        UIManager:unschedule(self._tail_cb)
        self._tail_scheduled = false
    end
    if self._settle_scheduled then
        UIManager:unschedule(self._settle_cb)
        self._settle_scheduled = false
    end
end

function SliderWidget:_trackBounds()
    local r = self.knob_radius
    return r, (self.width or 0) - r
end

function SliderWidget:_valueToX(v)
    local x0, x1 = self:_trackBounds()
    local range = self.max_val - self.min_val
    if range == 0 then return x0 end
    return x0 + (v - self.min_val) / range * (x1 - x0)
end

function SliderWidget:_xToValue(local_x)
    local x0, x1 = self:_trackBounds()
    local frac = (local_x - x0) / max(1, x1 - x0)
    if frac < 0 then frac = 0 elseif frac > 1 then frac = 1 end
    return max(self.min_val, min(self.max_val, Math.round(self.min_val + frac * (self.max_val - self.min_val))))
end

function SliderWidget:_knobAbsX()
    return floor((self.dimen and self.dimen.x or 0) + self:_valueToX(self.value))
end

function SliderWidget:_isNearKnob(abs_x)
    return abs(abs_x - self:_knobAbsX()) <= self.knob_radius * 1.5
end

function SliderWidget:_recordDirtyValue(v)
    if not self._dirty_min_val or v < self._dirty_min_val then
        self._dirty_min_val = v
    end
    if not self._dirty_max_val or v > self._dirty_max_val then
        self._dirty_max_val = v
    end
end

function SliderWidget:hitTest(pos, pad_x, pad_y)
    local d = self.dimen
    if not d or not d.x or not d.y or not pos then return false end
    local px = pad_x or self._hit_pad_x or 0
    local py = pad_y or self._hit_pad_y or 0
    return pos.x >= d.x - px and pos.x <= d.x + d.w + px
       and pos.y >= d.y - py and pos.y <= d.y + d.h + py
end

function SliderWidget:consumeDirtyDimen()
    if not self.dimen or not self.dimen.x or not self.dimen.w or self.dimen.w <= 0 then
        return self.dimen
    end
    local sx, sw = self.dimen.x, self.dimen.w
    local range = self.max_val - self.min_val
    if range <= 0 then return self.dimen end

    local v_min = min(self._dirty_min_val or self.value, self._painted_value or self.value, self.value)
    local v_max = max(self._dirty_max_val or self.value, self._painted_value or self.value, self.value)
    self._dirty_min_val = self.value
    self._dirty_max_val = self.value

    local f0 = max(0, min(1, (v_min - self.min_val) / range))
    local f1 = max(0, min(1, (v_max - self.min_val) / range))
    local pad = ceil(self.knob_radius * 1.25) + S24
    local x0 = max(sx, sx + floor(f0 * sw) - pad)
    local x1 = min(sx + sw, sx + ceil(f1 * sw) + pad)
    if x1 <= x0 then
        return self.dimen
    end
    return Geom:new{ x = x0, y = self.dimen.y, w = x1 - x0, h = self.dimen.h }
end

function SliderWidget:_paintNow(mode)
    self._tail_scheduled = false
    if self._disposed then return end
    self._last_fast_ms = nowMs()

    local lbl_str = self.value_format and self.value_format(self.value) or tostring(self.value)
    local lbl_changed = (lbl_str ~= self._last_label_str)
    if lbl_changed then
        self._last_label_str = lbl_str
        if self.value_label then
            self.value_label:setText(lbl_str)
        end
    end

    if self.dimen and self.dimen.x and self.dimen.w and self.dimen.w > 0 and Screen and Screen.bb then
        local sx, sy = self.dimen.x, self.dimen.y
        self:paintTo(Screen.bb, sx, sy)
        UIManager:setDirty(nil, mode or "fast", self.dimen)

        if self.value_label and self.value_box and (lbl_changed or mode ~= "fast") then
            local bx = self.value_box._paint_x or (self.value_box.dimen and self.value_box.dimen.x)
            local by = self.value_box._paint_y or (self.value_box.dimen and self.value_box.dimen.y)
            local bw = self.value_box.dimen and self.value_box.dimen.w
            local bh = self.value_box.dimen and self.value_box.dimen.h
            if bx and by and bw and bh and bw > 0 and bh > 0 then
                Screen.bb:paintRect(bx, by, bw, bh, self.knob_bg_color)
                self.value_box:paintTo(Screen.bb, bx, by)
                UIManager:setDirty(nil, mode or "fast", Geom:new{ x = bx, y = by, w = bw, h = bh })
            end
        end

        if mode == "fast" then
            if self._settle_scheduled then
                UIManager:unschedule(self._settle_cb)
            end
            self._settle_scheduled = true
            UIManager:scheduleIn(0.18, self._settle_cb)
        elseif self._settle_scheduled then
            UIManager:unschedule(self._settle_cb)
            self._settle_scheduled = false
        end
    elseif self.show_parent then
        UIManager:setDirty(self.show_parent, "ui", self.dimen)
    else
        UIManager:setDirty(self, function() return "ui", self.dimen end)
    end
end

function SliderWidget:_scheduleVisualUpdate(mode, immediate)
    if self._disposed then return end
    self._pending_mode = mode or "fast"
    if immediate then
        if self._tail_scheduled then
            UIManager:unschedule(self._tail_cb)
            self._tail_scheduled = false
        end
        self:_paintNow(self._pending_mode)
        return
    end
    local now_ms = nowMs()
    if not self._last_fast_ms or (now_ms - self._last_fast_ms) >= LIVE_FAST_MS then
        if self._tail_scheduled then
            UIManager:unschedule(self._tail_cb)
            self._tail_scheduled = false
        end
        self:_paintNow(self._pending_mode)
    elseif not self._tail_scheduled then
        self._tail_scheduled = true
        local remain_ms = max(4, min(LIVE_TAIL_MS, LIVE_FAST_MS - (now_ms - self._last_fast_ms)))
        UIManager:scheduleIn(remain_ms / 1000, self._tail_cb)
    end
end

function SliderWidget:setValue(val, silent)
    local clamped = max(self.min_val, min(self.max_val, Math.round(val)))
    if clamped ~= self.value then
        self:_recordDirtyValue(self.value)
        self:_recordDirtyValue(clamped)
        self.value = clamped
        if not silent and self.callback then
            self.callback(clamped, false)
        end
        self:_scheduleVisualUpdate("ui", true)
    end
end

function SliderWidget:applyPosition(abs_x, force_cb)
    local local_x = abs_x - (self.dimen and self.dimen.x or 0)
    local new_val = self:_xToValue(local_x)
    local is_dragging = self._dragging
    if new_val ~= self.value then
        self:_recordDirtyValue(self.value)
        self:_recordDirtyValue(new_val)
        self.value = new_val
        if self.callback then
            self.callback(new_val, is_dragging)
        end
        if is_dragging then
            self:_scheduleVisualUpdate("fast", false)
        else
            self:_scheduleVisualUpdate("ui", true)
        end
    elseif force_cb then
        if self.callback then
            self.callback(self.value, is_dragging)
        end
        if not is_dragging then
            self:_scheduleVisualUpdate("ui", true)
        end
    end
end

-- Raw touch handlers (zero GestureDetector deadzone / hold delay)
function SliderWidget:handleRawDown(x, y)
    if self._disposed then return false end
    if self.is_drag_blocked and self.is_drag_blocked() then return false end
    if not self:hitTest({ x = x, y = y }) then return false end
    self._dragging = true
    if self:_isNearKnob(x) then
        self._grab_offset_x = x - self:_knobAbsX()
    else
        self._grab_offset_x = 0
        self:applyPosition(x, true)
    end
    return true
end

function SliderWidget:handleRawMove(x, _y)
    if not self._dragging or self._disposed then return false end
    self:applyPosition(x - (self._grab_offset_x or 0), false)
    return true
end

function SliderWidget:handleRawUp(x, _y)
    if not self._dragging then return false end
    self._dragging = false
    local adj_x = x and (x - (self._grab_offset_x or 0)) or nil
    self._grab_offset_x = nil
    if adj_x then
        self:applyPosition(adj_x, true)
    else
        if self.callback then self.callback(self.value, false) end
        self:_scheduleVisualUpdate("ui", true)
    end
    return true
end

-- Fallback gesture handlers (strictly require touch to START on the slider!)
function SliderWidget:onTap(_, ges)
    if self.is_drag_blocked and self.is_drag_blocked() then return false end
    if not (ges and ges.pos and self:hitTest(ges.pos)) then return false end
    self._dragging = false
    self:applyPosition(ges.pos.x, true)
    return true
end

function SliderWidget:onPan(_, ges)
    if not (ges and ges.pos) then return false end
    if self.is_drag_blocked and self.is_drag_blocked() then
        self._dragging = false
        return false
    end
    if self._dragging then
        self:applyPosition(ges.pos.x, false)
        return true
    end
    -- Only begin dragging if the gesture ORIGINATED on the slider (never mid-panel-drag!)
    local start_pos = ges.start_pos
    if not (start_pos and self:hitTest(start_pos)) then
        return false
    end
    local dir = ges.direction
    if dir == "north" or dir == "south" then
        local rel = ges.relative
        if not rel or abs(rel.y or 0) > abs(rel.x or 0) * 2 then
            return false
        end
    end
    self._dragging = true
    self:applyPosition(ges.pos.x, false)
    return true
end

function SliderWidget:onPanRelease(_, ges)
    if not self._dragging then return false end
    self._dragging = false
    self._grab_offset_x = nil
    if ges and ges.pos then
        self:applyPosition(ges.pos.x, true)
    else
        if self.callback then self.callback(self.value, false) end
        self:_scheduleVisualUpdate("ui", true)
    end
    return true
end

local function isHorizontalish(dir)
    return dir == "east" or dir == "west"
        or dir == "northeast" or dir == "northwest"
        or dir == "southeast" or dir == "southwest"
end

local function hSign(dir)
    if dir == "east" or dir == "northeast" or dir == "southeast" then
        return 1
    end
    return -1
end

function SliderWidget:onSwipe(_, ges)
    if not ges then return false end
    if self.is_drag_blocked and self.is_drag_blocked() then
        self._dragging = false
        return false
    end
    local was_dragging = self._dragging
    if not was_dragging then
        if not isHorizontalish(ges.direction) then return false end
        if not (ges.pos and self:hitTest(ges.pos)) then return false end
    end
    self._dragging = false
    self._grab_offset_x = nil
    local end_x = (ges.end_pos and ges.end_pos.x)
               or (ges.pos and (ges.pos.x + hSign(ges.direction) * (ges.distance or 0)))
    if end_x then
        self:applyPosition(end_x, true)
    else
        if self.callback then self.callback(self.value, false) end
        self:_scheduleVisualUpdate("ui", true)
    end
    return true
end

function SliderWidget:onMultiSwipe(_, ges)
    if not self._dragging then return false end
    self._dragging = false
    self._grab_offset_x = nil
    local end_x = (ges and ges.end_pos and ges.end_pos.x)
               or (ges and ges.pos and ges.pos.x)
    if end_x then
        self:applyPosition(end_x, true)
    else
        if self.callback then self.callback(self.value, false) end
        self:_scheduleVisualUpdate("ui", true)
    end
    return true
end

function SliderWidget:paintTo(bb, x, y)
    self.dimen = Geom:new{ x = x, y = y, w = self.width, h = self.height }
    self._painted_value = self.value

    local w = self.width or 0
    local h = self.height
    local r = self.knob_radius
    local track_cy = floor(y + h * 0.5)
    local th = self.track_height
    local fh = self.fill_height
    local track_y = track_cy - floor(th * 0.5)
    local fill_y = track_cy - floor(fh * 0.5)
    local knob_x = floor(x + self:_valueToX(self.value))
    local track_x0 = x + r
    local track_w = max(1, w - 2 * r)
    local fill_w = max(0, knob_x - track_x0)

    -- Clean white background for zero ghosting in fast mode
    bb:paintRect(x, y, w, h, self.knob_bg_color)
    -- Rounded track + filled segment
    paintPill(bb, track_x0, track_y, track_w, th, self.track_color)
    if fill_w > 0 then
        paintPill(bb, track_x0, fill_y, fill_w, fh, self.fill_color)
    end
    -- Crisp solid NeoSlider knob: white halo + solid black disc (zero A2 breakup)
    paintCircle(bb, knob_x, track_cy, r, self.knob_bg_color)
    paintCircle(bb, knob_x, track_cy, max(2, r - S2), self.knob_color)
end

function SliderWidget:getSize()
    return Geom:new{ w = self.width, h = self.height }
end

-- KOPencil native raw multi-touch capture for ultra-smooth slider dragging.
-- Claims ONLY touch streams that begin directly inside a slider widget's bounds.

local function releaseCapturedSlider(state, release_x, release_y)
    local active_slider = state.widget
    state.slot_id = nil
    state.track_id = nil
    state.widget = nil
    state.last_x = nil
    state.last_y = nil
    if active_slider then
        pcall(active_slider.handleRawUp, active_slider, release_x, release_y)
    end
end

local function findSliderAtPoint(host, list_fn, sx, sy)
    local items = list_fn(host)
    if type(items) ~= "table" then return nil end
    for idx = 1, #items do
        local candidate = items[idx]
        if candidate and candidate:handleRawDown(sx, sy) then
            return candidate
        end
    end
    return nil
end

local function filterSliderTouchBatch(host, state, detector, batch, list_fn, guard_fn)
    local claimed_indices = nil
    local count = #batch

    for idx = 1, count do
        local ev = batch[idx]
        local slot_num = ev.slot or 0
        local tracking_id = ev.id
        local pressed = (tracking_id ~= nil) and (tracking_id >= 0)

        if state.slot_id ~= nil and slot_num == state.slot_id then
            if pressed and tracking_id == state.track_id then
                if ev.x and ev.y and state.widget then
                    local sx, sy = rawToScreenXY(ev)
                    if sx and sy and (sx ~= state.last_x or sy ~= state.last_y) then
                        state.last_x = sx
                        state.last_y = sy
                        state.widget:handleRawMove(sx, sy)
                    end
                end
                claimed_indices = claimed_indices or {}
                claimed_indices[idx] = true
            else
                local end_x, end_y = state.last_x, state.last_y
                if ev.x and ev.y then
                    local sx, sy = rawToScreenXY(ev)
                    if sx and sy then
                        end_x, end_y = sx, sy
                    end
                end
                releaseCapturedSlider(state, end_x, end_y)
                if not pressed then
                    claimed_indices = claimed_indices or {}
                    claimed_indices[idx] = true
                end
            end
        elseif state.slot_id == nil and pressed and ev.x and ev.y then
            local no_other_contacts = ((detector.contact_count or 0) == 0)
                and (not detector:getContact(slot_num))
            if no_other_contacts and (not guard_fn or guard_fn(host)) and isTopWindow(host) then
                local sx, sy = rawToScreenXY(ev)
                if sx and sy then
                    local hit_widget = findSliderAtPoint(host, list_fn, sx, sy)
                    if hit_widget then
                        state.slot_id = slot_num
                        state.track_id = tracking_id
                        state.last_x = sx
                        state.last_y = sy
                        state.widget = hit_widget
                        claimed_indices = claimed_indices or {}
                        claimed_indices[idx] = true
                    end
                end
            end
        end
    end

    if not claimed_indices then
        return batch
    end

    local remaining = {}
    for idx = 1, count do
        if not claimed_indices[idx] then
            remaining[#remaining + 1] = batch[idx]
        end
    end
    return remaining
end

function SliderWidget.installRawTouch(host, get_sliders, can_active)
    local detector = Device.input and Device.input.gesture_detector
    if not host or host._kop_slider_hook then return false end
    if not (detector and type(detector.feedEvent) == "function"
            and type(detector.getContact) == "function") then
        return false
    end

    local state = {
        slot_id = nil,
        track_id = nil,
        widget = nil,
        last_x = nil,
        last_y = nil,
    }

    local prev_feed = detector.feedEvent
    local prev_feed_own = rawget(detector, "feedEvent")
    local prev_drop = type(detector.dropContacts) == "function" and detector.dropContacts or nil
    local prev_drop_own = prev_drop and rawget(detector, "dropContacts") or nil

    local hook = {
        detector = detector,
        state = state,
        prev_feed_own = prev_feed_own,
        prev_drop_own = prev_drop_own,
        active = true,
    }

    local function feedProxy(det_self, batch)
        if hook.active and type(batch) == "table" then
            local ok, filtered = pcall(filterSliderTouchBatch, host, state, det_self, batch, get_sliders, can_active)
            if ok then
                batch = filtered
            else
                hook.active = false
            end
        end
        return prev_feed(det_self, batch)
    end

    hook.feed_proxy = feedProxy
    detector.feedEvent = feedProxy

    if prev_drop then
        local function dropProxy(det_self, ...)
            if hook.active and state.slot_id ~= nil then
                releaseCapturedSlider(state, nil, nil)
            end
            return prev_drop(det_self, ...)
        end
        hook.drop_proxy = dropProxy
        detector.dropContacts = dropProxy
    end

    host._kop_slider_hook = hook
    return true
end

function SliderWidget.uninstallRawTouch(host)
    local hook = host and host._kop_slider_hook
    if not hook then return end
    hook.active = false
    if hook.state and hook.state.slot_id ~= nil then
        releaseCapturedSlider(hook.state, nil, nil)
    end
    local detector = hook.detector
    if detector then
        if rawget(detector, "feedEvent") == hook.feed_proxy then
            detector.feedEvent = hook.prev_feed_own
        end
        if hook.drop_proxy and rawget(detector, "dropContacts") == hook.drop_proxy then
            detector.dropContacts = hook.prev_drop_own
        end
    end
    host._kop_slider_hook = nil
end

return SliderWidget
