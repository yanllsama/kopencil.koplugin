--[[--
2D Stroke Math & Screen Coordinate Transforms for KOPencil (kopencil.koplugin) — Author: yanllsama.

Provides pure LuaJIT/Lua 5.1 coordinate rotation transforms and fast squared-distance
hit-testing for eraser and spatial clustering operations.

@module kopencil.lib.geometry
--]]--

local floor, min, max, abs = math.floor, math.min, math.max, math.abs

local Geo = {}

-- Orientation identifiers matching KOReader Screen rotation modes
Geo.ORIENT_PORTRAIT      = 0
Geo.ORIENT_LANDSCAPE_CW  = 1
Geo.ORIENT_INVERTED      = 2
Geo.ORIENT_LANDSCAPE_CCW = 3

--- Map raw hardware digitizer (rx, ry) into logical display coordinates for the active rotation.
-- Matches KOReader GestureDetector:translateCoordinates for modes 0..3.
function Geo.mapDigitizerToScreen(rx, ry, orient, screen_w, screen_h)
    local x = rx or 0
    local y = ry or 0
    local w = screen_w or 0
    local h = screen_h or 0
    if orient == 1 then
        return max(0, w - 1 - y), x
    elseif orient == 2 then
        return max(0, w - 1 - x), max(0, h - 1 - y)
    elseif orient == 3 then
        return y, max(0, h - 1 - x)
    end
    return x, y
end

--- Compute axis-aligned bounding box { x0, y0, x1, y1 } for a polyline point list.
function Geo.computeBounds(pts)
    if not pts or #pts == 0 then return nil end
    local x0, y0 = pts[1].x, pts[1].y
    local x1, y1 = x0, y0
    for i = 2, #pts do
        local p = pts[i]
        if p.x < x0 then x0 = p.x end
        if p.y < y0 then y0 = p.y end
        if p.x > x1 then x1 = p.x end
        if p.y > y1 then y1 = p.y end
    end
    return { x0 = x0, y0 = y0, x1 = x1, y1 = y1 }
end

--- Squared Euclidean distance from point (px, py) to line segment (ax, ay)-(bx, by).
function Geo.pointToSegmentDistSq(px, py, ax, ay, bx, by)
    local vx = bx - ax
    local vy = by - ay
    local len_sq = vx * vx + vy * vy
    if len_sq <= 1e-6 then
        local dx = px - ax
        local dy = py - ay
        return dx * dx + dy * dy
    end
    local proj = ((px - ax) * vx + (py - ay) * vy) / len_sq
    if proj < 0 then
        proj = 0
    elseif proj > 1 then
        proj = 1
    end
    local cx = ax + proj * vx
    local cy = ay + proj * vy
    local dx = px - cx
    local dy = py - cy
    return dx * dx + dy * dy
end

--- Fast hit-test checking whether (px, py) lies within `radius` pixels of a stroke polyline.
function Geo.hitsPolyline(px, py, pts, radius)
    if not pts or #pts == 0 then return false end
    local r = max(1, radius or 10)
    local r_sq = r * r
    local count = #pts
    if count == 1 then
        local dx = px - pts[1].x
        local dy = py - pts[1].y
        return (dx * dx + dy * dy) <= r_sq
    end
    for i = 2, count do
        local a = pts[i - 1]
        local b = pts[i]
        -- Quick segment AABB rejection avoids divisions on far segments
        local min_x = a.x < b.x and a.x or b.x
        local max_x = a.x > b.x and a.x or b.x
        if px >= min_x - r and px <= max_x + r then
            local min_y = a.y < b.y and a.y or b.y
            local max_y = a.y > b.y and a.y or b.y
            if py >= min_y - r and py <= max_y + r then
                if Geo.pointToSegmentDistSq(px, py, a.x, a.y, b.x, b.y) <= r_sq then
                    return true
                end
            end
        end
    end
    return false
end

--- Check whether two axis-aligned boxes overlap when expanded by `margin` pixels.
function Geo.boundsNear(a, b, margin)
    if not (a and b) then return false end
    local m = margin or 0
    return not (a.x1 + m < b.x0 or b.x1 + m < a.x0 or a.y1 + m < b.y0 or b.y1 + m < a.y0)
end

--- Union two bounding boxes in place or return a fresh merged box.
function Geo.mergeBounds(a, b)
    if not a then return b and { x0 = b.x0, y0 = b.y0, x1 = b.x1, y1 = b.y1 } or nil end
    if not b then return { x0 = a.x0, y0 = a.y0, x1 = a.x1, y1 = a.y1 } end
    return {
        x0 = min(a.x0, b.x0),
        y0 = min(a.y0, b.y0),
        x1 = max(a.x1, b.x1),
        y1 = max(a.y1, b.y1),
    }
end

--- Clamp an integer rectangle { x, y, w, h } inside display bounds [0..sw, 0..sh].
function Geo.clampRect(x0, y0, x1, y1, pad, sw, sh)
    local p = pad or 0
    local rx = max(0, floor(x0 - p))
    local ry = max(0, floor(y0 - p))
    local rx1 = min(sw, floor(x1 + p + 0.999))
    local ry1 = min(sh, floor(y1 + p + 0.999))
    local rw = rx1 - rx
    local rh = ry1 - ry
    if rw <= 0 or rh <= 0 then return nil end
    return { x = rx, y = ry, w = rw, h = rh }
end

--- Manhattan distance helper for micro-jitter & hold-still checks.
function Geo.manhattan(x1, y1, x2, y2)
    return abs((x2 or 0) - (x1 or 0)) + abs((y2 or 0) - (y1 or 0))
end

return Geo
