--[[--
Eraser Ring Cursor for KOPencil (kopencil.koplugin) — Author: yanllsama.

Draws a high-contrast black-and-white ring under the stylus tip while erasing
using a pure-integer midpoint circle extent table (zero sqrt calls in the
render loop) and a reusable Blitbuffer pixel snapshot so underlying page pixels
are restored cleanly without ghosting.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.eraser_ring
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local time = require("ui/time")

local floor, ceil, max, min = math.floor, math.ceil, math.max, math.min

local EraserRing = {}
local UPDATE_COOLDOWN_MS = 35

-- Cache integer half-widths per radius via Bresenham / Midpoint circle stepping (no sqrt).
local _extent_cache = {}

local function getCircleExtents(radius)
    local r = floor(radius + 0.5)
    if r <= 0 then return nil end
    local cached = _extent_cache[r]
    if cached then return cached end

    local ext = {}
    for dy = 0, r do
        ext[dy] = 0
    end

    local x = r
    local y = 0
    local err = 1 - r
    while x >= y do
        if x > ext[y] then ext[y] = x end
        if y > ext[x] then ext[x] = y end
        y = y + 1
        if err < 0 then
            err = err + 2 * y + 1
        else
            x = x - 1
            err = err + 2 * (y - x) + 1
        end
    end

    -- Ensure monotonic non-increasing outer hull for clean solid bands
    for dy = r - 1, 0, -1 do
        if ext[dy] < ext[dy + 1] then
            ext[dy] = ext[dy + 1]
        end
    end

    _extent_cache[r] = ext
    return ext
end

local function ringStrokeWidth()
    return max(3, floor(Device.screen:scaleBySize(2.0) + 0.5))
end

-- Paint a horizontal span clipped to [0, bw)
local function paintClippedRow(bb, bw, y, left_x, right_x, tint)
    local x0 = max(0, left_x)
    local x1 = min(bw, right_x)
    if x1 > x0 then
        bb:paintRect(x0, y, x1 - x0, 1, tint)
    end
end

-- Rasterize an annulus [inner_r, outer_r] around integer center (cx, cy) using 4-way symmetry
local function rasterizeAnnulus(bb, cx, cy, outer_r, inner_r, tint)
    local out_ext = getCircleExtents(outer_r)
    if not out_ext then return end
    local in_ext = (inner_r and inner_r > 0) and getCircleExtents(inner_r) or nil
    local bw, bh = bb:getWidth(), bb:getHeight()
    local icx = floor(cx + 0.5)
    local icy = floor(cy + 0.5)
    local r_out = floor(outer_r + 0.5)
    local r_in = in_ext and floor(inner_r + 0.5) or -1

    for dy = 0, r_out do
        local ho = out_ext[dy]
        local hi = (in_ext and dy <= r_in) and in_ext[dy] or -1

        -- Paint bottom row (icy + dy) and mirrored top row (icy - dy)
        local rows = (dy == 0) and { icy } or { icy - dy, icy + dy }
        for k = 1, #rows do
            local ry = rows[k]
            if ry >= 0 and ry < bh then
                if hi >= 0 then
                    paintClippedRow(bb, bw, ry, icx - ho, icx - hi, tint)
                    paintClippedRow(bb, bw, ry, icx + hi + 1, icx + ho + 1, tint)
                else
                    paintClippedRow(bb, bw, ry, icx - ho, icx + ho + 1, tint)
                end
            end
        end
    end
end

function EraserRing.new()
    return {
        saved_bb = nil,
        saved_bb_w = 0,
        saved_bb_h = 0,
        saved_bb_type = nil,
        saved_x = 0,
        saved_y = 0,
        saved_w = 0,
        saved_h = 0,
        visible = false,
        last_update = nil,
    }
end

local function restoreSnapshot(state, screen_bb)
    if not (state.visible and state.saved_bb and screen_bb) then return nil end
    local rx, ry, rw, rh = state.saved_x, state.saved_y, state.saved_w, state.saved_h
    screen_bb:blitFrom(state.saved_bb, rx, ry, 0, 0, rw, rh)
    state.visible = false
    return { x = rx, y = ry, w = rw, h = rh }
end

local function ensureSnapshotBuffer(state, need_w, need_h, radius, pad, bb_type)
    if state.saved_bb and state.saved_bb_w >= need_w and state.saved_bb_h >= need_h
            and state.saved_bb_type == bb_type then
        return true
    end
    if state.saved_bb then
        state.saved_bb:free()
        state.saved_bb = nil
    end
    local cap_w = max(need_w, radius * 2 + pad * 2 + 4)
    local cap_h = max(need_h, radius * 2 + pad * 2 + 4)
    local ok, buf = pcall(Blitbuffer.new, cap_w, cap_h, bb_type)
    if ok and buf then
        state.saved_bb = buf
        state.saved_bb_w = cap_w
        state.saved_bb_h = cap_h
        state.saved_bb_type = bb_type
        return true
    end
    return false
end

function EraserRing.hide(state, refresh)
    if not state then return nil end
    state.last_update = nil
    local scr = Device.screen
    local restored = restoreSnapshot(state, scr and scr.bb)
    if not restored then return nil end
    if refresh and restored.w > 0 and restored.h > 0 then
        scr:refreshFast(restored.x, restored.y, restored.w, restored.h)
    end
    return restored
end

function EraserRing.moveTo(state, cx, cy, radius, force)
    local scr = Device.screen
    if not (state and scr and scr.bb) then return end

    local now = time.now()
    if not force and state.last_update and time.to_ms(now - state.last_update) < UPDATE_COOLDOWN_MS then
        return
    end
    state.last_update = now

    local r = max(6, floor(radius or 20))
    local sw, sh = scr:getWidth(), scr:getHeight()
    local prev_box = restoreSnapshot(state, scr.bb)

    local pad = 3
    local x0 = max(0, floor(cx - r - pad))
    local y0 = max(0, floor(cy - r - pad))
    local x1 = min(sw, ceil(cx + r + pad))
    local y1 = min(sh, ceil(cy + r + pad))
    local bw = x1 - x0
    local bh = y1 - y0
    if bw <= 0 or bh <= 0 then return end

    if ensureSnapshotBuffer(state, bw, bh, r, pad, scr.bb:getType()) then
        state.saved_bb:blitFrom(scr.bb, 0, 0, x0, y0, bw, bh)
        state.saved_x = x0
        state.saved_y = y0
        state.saved_w = bw
        state.saved_h = bh
        state.visible = true
    end

    local stroke = ringStrokeWidth()
    local inner_black = max(1, r - stroke)
    local inner_white = max(0, inner_black - 2)
    rasterizeAnnulus(scr.bb, cx, cy, r, inner_black, Blitbuffer.COLOR_BLACK)
    rasterizeAnnulus(scr.bb, cx, cy, inner_black, inner_white, Blitbuffer.COLOR_WHITE)

    local ux0, uy0, ux1, uy1 = x0, y0, x1, y1
    if prev_box then
        ux0 = min(ux0, prev_box.x)
        uy0 = min(uy0, prev_box.y)
        ux1 = max(ux1, prev_box.x + prev_box.w)
        uy1 = max(uy1, prev_box.y + prev_box.h)
    end
    scr:refreshFast(ux0, uy0, ux1 - ux0, uy1 - uy0)
end

function EraserRing.discard(state)
    if not state then return end
    state.visible = false
    state.last_update = nil
end

function EraserRing.free(state)
    if not state then return end
    if state.saved_bb then
        state.saved_bb:free()
        state.saved_bb = nil
    end
    state.saved_bb_w = 0
    state.saved_bb_h = 0
    state.saved_bb_type = nil
    state.visible = false
    state.last_update = nil
end

return EraserRing
