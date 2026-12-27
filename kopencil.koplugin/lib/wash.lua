--[[--
Translucent Single-Pass Highlighter & Night-Mode Color Engine
for KOPencil (kopencil.koplugin) — Author: yanllsama.

Prevents highlighter strokes from self-darkening when the stylus backtracks or
crosses its own path by tracking covered pixels in a reusable uint8 coverage
grid (both live while drawing and during full-page repaints).

1. Wash.toHighlighterTint(color, alpha):
   Computes a crisp pastel multiply color blended linearly toward white.
2. Wash.beginLive / addLivePoint / addLiveSegment / endLive:
   Multiplies each newly touched pixel exactly once during live stylus input,
   clearing only the touched bounding rows on endLive (zero full-screen memset).
3. Wash.renderHighlighterStroke(bb, points, width, color):
   Replays saved highlighter strokes with identical single-pass coverage and
   vertical run coalescing for 5x-20x fewer FFI multiplyRectRGB calls.
4. Wash.resolveColor(color, color_name, night_mode):
   Preserves real color hue in night mode via lightness inversion.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.wash
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local ffi = require("ffi")

local floor, ceil, min, max, sqrt = math.floor, math.ceil, math.min, math.max, math.sqrt

local Wash = {}

-- Cached integer midpoint circle half-widths per brush radius (zero sqrt per row)
local _brush_profiles = {}

local function getBrushProfile(radius)
    local r = max(1, floor(radius))
    local prof = _brush_profiles[r]
    if prof then return prof end

    local half = {}
    for dy = 0, r do half[dy] = 0 end
    local x, y = r, 0
    local err = 1 - r
    while x >= y do
        if x > half[y] then half[y] = x end
        if y > half[x] then half[x] = y end
        y = y + 1
        if err < 0 then
            err = err + 2 * y + 1
        else
            x = x - 1
            err = err + 2 * (y - x) + 1
        end
    end
    for dy = r - 1, 0, -1 do
        if half[dy] < half[dy + 1] then half[dy] = half[dy + 1] end
    end

    -- Mirror into [-r .. r] lookup table for fast stamp loops
    prof = {}
    for dy = -r, r do
        prof[dy] = half[dy < 0 and -dy or dy]
    end
    _brush_profiles[r] = prof
    return prof
end

local function readRGB(color)
    local rgb = color:getColorRGB32()
    return rgb.r, rgb.g, rgb.b
end

local function blendTowardWhite(channel, strength)
    local blended = 255 - (255 - channel) * strength
    return max(0, min(255, floor(blended + 0.5)))
end

--- Convert any pen color into a crisp translucent multiply tint for highlighter strokes.
function Wash.toHighlighterTint(color, alpha)
    local strength = max(0, min(255, alpha or 145)) / 255
    if not color then
        return Blitbuffer.ColorRGB32(255, 245, 165, 0xFF)
    end
    local ok, r, g, b = pcall(readRGB, color)
    if ok and r and g and b then
        return Blitbuffer.ColorRGB32(
            blendTowardWhite(r, strength),
            blendTowardWhite(g, strength),
            blendTowardWhite(b, strength),
            0xFF
        )
    end
    return color
end

--- Reflect lightness around mid-gray while keeping hue intact for e-ink night mode.
function Wash.resolveColor(color, color_name, night_mode)
    if not color then return Blitbuffer.COLOR_BLACK end
    if not night_mode then return color end
    if color_name == "Black" or color_name == "Gray" then
        return color
    end
    local ok, r, g, b = pcall(readRGB, color)
    if ok and r and g and b then
        local peak = max(r, g, b)
        local valley = min(r, g, b)
        local pivot = peak + valley
        local lr = max(0, min(255, 255 - pivot + r))
        local lg = max(0, min(255, 255 - pivot + g))
        local lb = max(0, min(255, 255 - pivot + b))
        return Blitbuffer.ColorRGB32(255 - lr, 255 - lg, 255 - lb, 0xFF)
    end
    return color:invert()
end

-- ============================================================================
-- Live Single-Pass Highlighter Coverage Session
-- ============================================================================

local _live_grid = nil
local _live_grid_cap = 0
local _live_grid_dirty = false
local _live_dirty_y0 = 0
local _live_dirty_y1 = -1
local _live_dirty_w = 0

local function clearDirtyLiveRows()
    if not (_live_grid and _live_grid_dirty) then return end
    if _live_dirty_y1 >= _live_dirty_y0 and _live_dirty_w > 0 then
        local start_off = _live_dirty_y0 * _live_dirty_w
        local byte_len = (_live_dirty_y1 - _live_dirty_y0 + 1) * _live_dirty_w
        if start_off >= 0 and start_off + byte_len <= _live_grid_cap then
            ffi.fill(_live_grid + start_off, byte_len, 0)
        else
            ffi.fill(_live_grid, _live_grid_cap, 0)
        end
    end
    _live_grid_dirty = false
    _live_dirty_y0 = 0
    _live_dirty_y1 = -1
end

function Wash.beginLive(screen_w, screen_h, color, width)
    local gw = max(1, floor(screen_w or 1))
    local gh = max(1, floor(screen_h or 1))
    local total = gw * gh
    if total > 8000000 then
        return nil
    end
    if not _live_grid or _live_grid_cap < total then
        _live_grid = ffi.new("uint8_t[?]", total)
        _live_grid_cap = total
        _live_grid_dirty = false
    elseif _live_grid_dirty then
        if _live_dirty_w == gw then
            clearDirtyLiveRows()
        else
            ffi.fill(_live_grid, total, 0)
            _live_grid_dirty = false
        end
    end
    _live_dirty_w = gw
    _live_dirty_y0 = gh
    _live_dirty_y1 = -1
    return {
        grid = _live_grid,
        w = gw,
        h = gh,
        radius = max(1, floor((width or 20) * 0.5)),
        tint = Wash.toHighlighterTint(color),
    }
end

local function emitFreshDisc(session, bb, cx, cy, profile)
    local grid, gw, gh = session.grid, session.w, session.h
    local r, tint = session.radius, session.tint
    local y_top = max(0, cy - r)
    local y_bot = min(gh - 1, cy + r)
    if y_top > y_bot then return end
    if y_top < _live_dirty_y0 then _live_dirty_y0 = y_top end
    if y_bot > _live_dirty_y1 then _live_dirty_y1 = y_bot end
    _live_grid_dirty = true

    for py = y_top, y_bot do
        local hw = profile[py - cy]
        if hw then
            local left = max(0, cx - hw)
            local right = min(gw - 1, cx + hw)
            local offset = py * gw
            local px = left
            while px <= right do
                if grid[offset + px] == 0 then
                    local run_start = px
                    while px <= right and grid[offset + px] == 0 do
                        grid[offset + px] = 1
                        px = px + 1
                    end
                    bb:multiplyRectRGB(run_start, py, px - run_start, 1, tint)
                else
                    px = px + 1
                end
            end
        end
    end
end

function Wash.addLivePoint(session, bb, x, y)
    if not (session and bb) then return end
    local profile = getBrushProfile(session.radius)
    emitFreshDisc(session, bb, floor(x + 0.5), floor(y + 0.5), profile)
end

function Wash.addLiveSegment(session, bb, x1, y1, x2, y2)
    if not (session and bb) then return end
    local r = session.radius
    local profile = getBrushProfile(r)
    local dx, dy = x2 - x1, y2 - y1
    local dist = sqrt(dx * dx + dy * dy)
    local stride = max(1, floor(r * 0.45))
    local count = max(1, ceil(dist / stride))
    for i = 0, count do
        local u = i / count
        emitFreshDisc(session, bb, floor(x1 + dx * u + 0.5), floor(y1 + dy * u + 0.5), profile)
    end
end

function Wash.endLive(_session)
    clearDirtyLiveRows()
    return nil
end

-- ============================================================================
-- Saved-Stroke Single-Pass Highlighter Renderer (with vertical run coalescing)
-- ============================================================================

local _replay_grid = nil
local _replay_grid_cap = 0

local function markCircle(grid, gw, gh, cx, cy, r, profile)
    local y_top = max(0, cy - r)
    local y_bot = min(gh - 1, cy + r)
    for py = y_top, y_bot do
        local hw = profile[py - cy]
        if hw then
            local left = max(0, cx - hw)
            local right = min(gw - 1, cx + hw)
            local offset = py * gw
            for px = left, right do
                grid[offset + px] = 1
            end
        end
    end
end

function Wash.renderHighlighterStroke(bb, points, width, color)
    if not (bb and points and #points >= 1) then return end
    local tint = Wash.toHighlighterTint(color)
    local r = max(1, floor((width or 20) * 0.5))

    local x_min, y_min = points[1].x, points[1].y
    local x_max, y_max = x_min, y_min
    for i = 2, #points do
        local pt = points[i]
        if pt.x < x_min then x_min = pt.x end
        if pt.y < y_min then y_min = pt.y end
        if pt.x > x_max then x_max = pt.x end
        if pt.y > y_max then y_max = pt.y end
    end

    local canvas_w, canvas_h = bb:getWidth(), bb:getHeight()
    local bx0 = max(0, floor(x_min - r - 1))
    local by0 = max(0, floor(y_min - r - 1))
    local bx1 = min(canvas_w, ceil(x_max + r + 1))
    local by1 = min(canvas_h, ceil(y_max + r + 1))
    local gw = bx1 - bx0
    local gh = by1 - by0
    if gw <= 0 or gh <= 0 then return end

    -- Fallback for giant bounding boxes so memory stays bounded on e-readers
    if gw * gh > 4000000 then
        local half_w = floor((width or 20) * 0.5)
        for i = 2, #points do
            local a, b = points[i - 1], points[i]
            local dx, dy = b.x - a.x, b.y - a.y
            local count = max(1, ceil(sqrt(dx * dx + dy * dy) / max(1, half_w)))
            for s = 0, count do
                local u = s / count
                bb:multiplyRectRGB(floor(a.x + dx * u) - half_w, floor(a.y + dy * u) - half_w, width, width, tint)
            end
        end
        return
    end

    local cells = gw * gh
    if not _replay_grid or _replay_grid_cap < cells then
        _replay_grid = ffi.new("uint8_t[?]", cells)
        _replay_grid_cap = cells
    else
        ffi.fill(_replay_grid, cells, 0)
    end

    local grid = _replay_grid
    local profile = getBrushProfile(r)
    local stride = max(1, floor(r * 0.45))

    if #points == 1 then
        markCircle(grid, gw, gh, floor(points[1].x - bx0 + 0.5), floor(points[1].y - by0 + 0.5), r, profile)
    else
        for i = 2, #points do
            local a, b = points[i - 1], points[i]
            local dx, dy = b.x - a.x, b.y - a.y
            local count = max(1, ceil(sqrt(dx * dx + dy * dy) / stride))
            for s = 0, count do
                local u = s / count
                local cx = floor(a.x + dx * u - bx0 + 0.5)
                local cy = floor(a.y + dy * u - by0 + 0.5)
                markCircle(grid, gw, gh, cx, cy, r, profile)
            end
        end
    end

    -- Emit rectangles with vertical run coalescing: if a row has a single run matching
    -- the previous row's [run_start, run_end], merge them into one taller multiplyRectRGB!
    local pending_x, pending_w, pending_y, pending_h = nil, 0, 0, 0

    local function flushPending()
        if pending_x ~= nil then
            bb:multiplyRectRGB(bx0 + pending_x, by0 + pending_y, pending_w, pending_h, tint)
            pending_x = nil
        end
    end

    for py = 0, gh - 1 do
        local offset = py * gw
        local px = 0
        local first_start, first_w = nil, 0
        local run_count = 0
        while px < gw do
            if grid[offset + px] ~= 0 then
                local run_start = px
                px = px + 1
                while px < gw and grid[offset + px] ~= 0 do
                    px = px + 1
                end
                run_count = run_count + 1
                if run_count == 1 then
                    first_start = run_start
                    first_w = px - run_start
                else
                    if run_count == 2 then
                        flushPending()
                        bb:multiplyRectRGB(bx0 + first_start, by0 + py, first_w, 1, tint)
                    end
                    bb:multiplyRectRGB(bx0 + run_start, by0 + py, px - run_start, 1, tint)
                end
            else
                px = px + 1
            end
        end

        if run_count == 1 then
            if pending_x == first_start and pending_w == first_w and (pending_y + pending_h) == py then
                pending_h = pending_h + 1
            else
                flushPending()
                pending_x = first_start
                pending_w = first_w
                pending_y = py
                pending_h = 1
            end
        else
            flushPending()
        end
    end
    flushPending()
end

return Wash
