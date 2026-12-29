--[[--
Geometric Hold-to-Straighten Recognizer for KOPencil (kopencil.koplugin) — Author: yanllsama.

Classifies freehand strokes into clean geometric primitives when the user pauses
the stylus tip at the end of a stroke:
  - Straight line ("line") — auto-levels within ~12 degrees to horizontal/vertical
  - Circle or ellipse ("ellipse") — snaps near-circles to exact circles
  - Rectangle or square ("rect") — snaps near-squares to exact squares
  - Triangle ("triangle") — detects 3-corner closed polygons via Ramer-Douglas-Peucker
Returns nil for normal handwriting, curves, and scribbles.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.recognize
--]]--

local sqrt, abs, min, max, floor = math.sqrt, math.abs, math.min, math.max, math.floor
local cos, sin, atan2, pi = math.cos, math.sin, math.atan2, math.pi
local Features = require("lib/features")

local Recognize = {}

local function hypot2(ax, ay, bx, by)
    local ux, uy = bx - ax, by - ay
    return ux * ux + uy * uy
end

local function segmentLength(ax, ay, bx, by)
    return sqrt(hypot2(ax, ay, bx, by))
end

-- Squared perpendicular distance from point (px, py) to finite segment A-B
local function pointToSegmentSq(px, py, ax, ay, bx, by)
    local sx, sy = bx - ax, by - ay
    local seg_sq = sx * sx + sy * sy
    if seg_sq < 1e-9 then
        return hypot2(px, py, ax, ay)
    end
    local proj = ((px - ax) * sx + (py - ay) * sy) / seg_sq
    if proj < 0 then
        proj = 0
    elseif proj > 1 then
        proj = 1
    end
    local cx = ax + sx * proj
    local cy = ay + sy * proj
    return hypot2(px, py, cx, cy)
end

-- Measure polyline arc length and axis-aligned bounding box in a single pass
local function analyzeStroke(pts)
    local first = pts[1]
    local min_x, min_y = first.x, first.y
    local max_x, max_y = first.x, first.y
    local arc_len = 0
    for i = 2, #pts do
        local prev, cur = pts[i - 1], pts[i]
        arc_len = arc_len + segmentLength(prev.x, prev.y, cur.x, cur.y)
        if cur.x < min_x then min_x = cur.x end
        if cur.y < min_y then min_y = cur.y end
        if cur.x > max_x then max_x = cur.x end
        if cur.y > max_y then max_y = cur.y end
    end
    return arc_len, min_x, min_y, max_x, max_y
end

-- Maximum perpendicular deviation of points from the chord connecting pts[1] and pts[#pts]
local function maxChordDeviation(pts, ax, ay, bx, by)
    local ux, uy = bx - ax, by - ay
    local chord_sq = ux * ux + uy * uy
    if chord_sq < 1e-9 then return 0 end
    local peak_sq = 0
    for i = 2, #pts - 1 do
        local p = pts[i]
        local cross = (p.y - ay) * ux - (p.x - ax) * uy
        local perp_sq = (cross * cross) / chord_sq
        if perp_sq > peak_sq then peak_sq = perp_sq end
    end
    return sqrt(peak_sq)
end

-- Resample a straight segment every ~16px so the eraser hits smoothly along its length
local function sampleSegment(ax, ay, bx, by)
    local length = segmentLength(ax, ay, bx, by)
    local slices = max(2, floor(length / 16))
    local res = {}
    for step = 0, slices do
        local ratio = step / slices
        res[#res + 1] = {
            x = floor(ax + (bx - ax) * ratio + 0.5),
            y = floor(ay + (by - ay) * ratio + 0.5),
        }
    end
    return res
end

-- Snap nearly horizontal or vertical lines cleanly to the nearest axis (~12 deg)
local function levelEndpoints(ax, ay, bx, by)
    local span_x = abs(bx - ax)
    local span_y = abs(by - ay)
    if span_y <= span_x * 0.2125 then
        local mid_y = floor((ay + by) * 0.5 + 0.5)
        ay, by = mid_y, mid_y
    elseif span_x <= span_y * 0.2125 then
        local mid_x = floor((ax + bx) * 0.5 + 0.5)
        ax, bx = mid_x, mid_x
    end
    return floor(ax + 0.5), floor(ay + 0.5), floor(bx + 0.5), floor(by + 0.5)
end

-- Build closed polygon path from ordered vertex list
local function sampleClosedPolygon(vertices)
    local res = {}
    local n = #vertices
    for idx = 1, n do
        local a = vertices[idx]
        local b = vertices[(idx % n) + 1]
        local edge = sampleSegment(a.x, a.y, b.x, b.y)
        local start_i = (idx == 1) and 1 or 2
        for j = start_i, #edge do
            res[#res + 1] = edge[j]
        end
    end
    return res
end

local function buildRectangle(x0, y0, x1, y1)
    local w, h = x1 - x0, y1 - y0
    if abs(w - h) <= max(w, h) * 0.18 then
        local side = floor((w + h) * 0.5 + 0.5)
        local cx, cy = (x0 + x1) * 0.5, (y0 + y1) * 0.5
        x0 = floor(cx - side * 0.5 + 0.5)
        y0 = floor(cy - side * 0.5 + 0.5)
        x1, y1 = x0 + side, y0 + side
    end
    return sampleClosedPolygon({
        { x = x0, y = y0 },
        { x = x1, y = y0 },
        { x = x1, y = y1 },
        { x = x0, y = y1 },
    })
end

local function buildEllipse(cx, cy, rx, ry)
    if abs(rx - ry) <= max(rx, ry) * 0.18 then
        local avg_r = (rx + ry) * 0.5
        rx, ry = avg_r, avg_r
    end
    local segments = max(28, min(72, floor((rx + ry) * 0.6)))
    local res = {}
    for i = 0, segments do
        local theta = (i / segments) * (2 * pi)
        res[#res + 1] = {
            x = floor(cx + rx * cos(theta) + 0.5),
            y = floor(cy + ry * sin(theta) + 0.5),
        }
    end
    return res
end

-- Iterative Ramer-Douglas-Peucker simplification for corner extraction
local function simplifyRDP(pts, i_start, i_end, eps_sq, out)
    local a, b = pts[i_start], pts[i_end]
    local far_idx = -1
    local far_sq = -1
    for i = i_start + 1, i_end - 1 do
        local p = pts[i]
        local d_sq = pointToSegmentSq(p.x, p.y, a.x, a.y, b.x, b.y)
        if d_sq > far_sq then
            far_sq = d_sq
            far_idx = i
        end
    end
    if far_sq > eps_sq and far_idx > i_start then
        simplifyRDP(pts, i_start, far_idx, eps_sq, out)
        simplifyRDP(pts, far_idx, i_end, eps_sq, out)
    else
        out[#out + 1] = b
    end
end

-- Extract dominant 3 vertices for triangle scoring (RDP first, extremal fallback)
local function findTriangleCorners(pts, cx, cy, diag)
    -- Try RDP on closed loop to see if it naturally reduces to 3 dominant corners
    local eps = max(8, diag * 0.09)
    local reduced = { pts[1] }
    simplifyRDP(pts, 1, #pts, eps * eps, reduced)
    -- Drop duplicate closing vertex if near start
    if #reduced >= 2 and hypot2(reduced[1].x, reduced[1].y, reduced[#reduced].x, reduced[#reduced].y) <= (diag * 0.28) ^ 2 then
        reduced[#reduced] = nil
    end
    if #reduced == 3 then
        return reduced[1], reduced[2], reduced[3]
    end

    -- Extremal 3-vertex fallback: farthest from centroid, farthest from v1, farthest from edge v1-v2
    local v1, best1 = pts[1], -1
    for i = 1, #pts do
        local d = hypot2(pts[i].x, pts[i].y, cx, cy)
        if d > best1 then best1 = d; v1 = pts[i] end
    end
    local v2, best2 = pts[1], -1
    for i = 1, #pts do
        local d = hypot2(pts[i].x, pts[i].y, v1.x, v1.y)
        if d > best2 then best2 = d; v2 = pts[i] end
    end
    local v3, best3 = pts[1], -1
    for i = 1, #pts do
        local d = pointToSegmentSq(pts[i].x, pts[i].y, v1.x, v1.y, v2.x, v2.y)
        if d > best3 then best3 = d; v3 = pts[i] end
    end
    return v1, v2, v3
end

--- Inspect a completed stroke and return a snapped geometric shape if matched.
-- @param pts array of {x=..., y=...}
-- @return snapped_pts, kind ("line"|"ellipse"|"rect"|"triangle") or nil
function Recognize.detect(pts)
    local n = pts and #pts or 0
    if n < 4 then return nil end

    local arc_len, min_x, min_y, max_x, max_y = analyzeStroke(pts)
    if arc_len < 24 then return nil end

    local bw, bh = max_x - min_x, max_y - min_y
    local diag = sqrt(bw * bw + bh * bh)
    if diag < 20 then return nil end

    local start_p, end_p = pts[1], pts[n]
    local chord = segmentLength(start_p.x, start_p.y, end_p.x, end_p.y)

    -- 1. Open Straight Line
    if chord >= 24 and chord >= arc_len * 0.86 then
        local max_dev = maxChordDeviation(pts, start_p.x, start_p.y, end_p.x, end_p.y)
        if max_dev <= max(10, chord * 0.08) then
            local ax, ay, bx, by = levelEndpoints(start_p.x, start_p.y, end_p.x, end_p.y)
            return sampleSegment(ax, ay, bx, by), "line"
        end
    end

    -- 1B. Arrow (->) and Margin Bracket (} / {) when enabled
    if Features.isEnabled("arrow_bracket_shapes") then
        -- 1B-a. Arrow: straight shaft followed by a sharp return barb near the tip
        local far_idx, far_d = 1, 0
        for i = 2, n do
            local d = segmentLength(start_p.x, start_p.y, pts[i].x, pts[i].y)
            if d > far_d then far_d = d; far_idx = i end
        end
        if far_d >= 36 and far_idx >= 4 and far_idx <= n - 2 then
            local tip = pts[far_idx]
            local shaft_dev = 0
            for i = 2, far_idx - 1 do
                local d_sq = pointToSegmentSq(pts[i].x, pts[i].y, start_p.x, start_p.y, tip.x, tip.y)
                if d_sq > shaft_dev then shaft_dev = d_sq end
            end
            local tail_len = segmentLength(tip.x, tip.y, end_p.x, end_p.y)
            if sqrt(shaft_dev) <= max(12, far_d * 0.12)
                    and tail_len >= max(12, far_d * 0.12)
                    and tail_len <= far_d * 0.48
                    and segmentLength(start_p.x, start_p.y, end_p.x, end_p.y) < far_d * 0.92 then
                local ax, ay, tx, ty = levelEndpoints(start_p.x, start_p.y, tip.x, tip.y)
                local ang = atan2(ty - ay, tx - ax)
                local head_len = max(14, min(32, floor(segmentLength(ax, ay, tx, ty) * 0.22)))
                local spread = 0.48 -- ~27.5 deg
                local w1x = floor(tx - head_len * cos(ang - spread) + 0.5)
                local w1y = floor(ty - head_len * sin(ang - spread) + 0.5)
                local w2x = floor(tx - head_len * cos(ang + spread) + 0.5)
                local w2y = floor(ty - head_len * sin(ang + spread) + 0.5)
                local out = sampleSegment(ax, ay, tx, ty)
                local b1 = sampleSegment(tx, ty, w1x, w1y)
                local b2 = sampleSegment(w1x, w1y, tx, ty)
                local b3 = sampleSegment(tx, ty, w2x, w2y)
                for _, seg in ipairs({ b1, b2, b3 }) do
                    for j = 2, #seg do out[#out + 1] = seg[j] end
                end
                return out, "arrow"
            end
        end

        -- 1B-b. Vertical Margin Bracket (} or {): tall open stroke whose middle bulges outward
        if bh >= 48 and bw >= 12 and bw <= bh * 0.45 and abs(start_p.y - end_p.y) >= bh * 0.72
                and abs(start_p.x - end_p.x) <= max(18, bw * 0.55) then
            local top_y = min(start_p.y, end_p.y)
            local bot_y = max(start_p.y, end_p.y)
            local base_x = floor((start_p.x + end_p.x) * 0.5 + 0.5)
            local mid_y = floor((top_y + bot_y) * 0.5 + 0.5)
            local bulge_dx = 0
            for i = 2, n - 1 do
                local dy_mid = abs(pts[i].y - mid_y)
                if dy_mid <= bh * 0.28 then
                    local dx = pts[i].x - base_x
                    if abs(dx) > abs(bulge_dx) then bulge_dx = dx end
                end
            end
            if abs(bulge_dx) >= max(10, bw * 0.45) then
                local dir = (bulge_dx > 0) and 1 or -1
                local arm = max(10, min(22, floor(abs(bulge_dx) * 0.85)))
                local spine_x = base_x + dir * floor(arm * 0.55)
                local tip_x = base_x + dir * arm
                local notch = max(6, floor(bh * 0.08))
                local verts = {
                    { x = base_x,  y = floor(top_y + 0.5) },
                    { x = spine_x, y = floor(top_y + notch + 0.5) },
                    { x = spine_x, y = mid_y - notch },
                    { x = tip_x,   y = mid_y },
                    { x = spine_x, y = mid_y + notch },
                    { x = spine_x, y = floor(bot_y - notch + 0.5) },
                    { x = base_x,  y = floor(bot_y + 0.5) },
                }
                local out = {}
                for i = 1, #verts - 1 do
                    local seg = sampleSegment(verts[i].x, verts[i].y, verts[i + 1].x, verts[i + 1].y)
                    for j = (i == 1 and 1 or 2), #seg do out[#out + 1] = seg[j] end
                end
                return out, "bracket"
            end
        end
    end

    -- 2. Closed Geometric Primitives (Circle/Ellipse, Rectangle/Square, Triangle)
    local close_tol = max(36, diag * 0.36)
    if chord > close_tol or bw < 22 or bh < 22 or arc_len < (bw + bh) * 1.16 then
        return nil
    end

    local cx = (min_x + max_x) * 0.5
    local cy = (min_y + max_y) * 0.5
    local rx = max(1, bw * 0.5)
    local ry = max(1, bh * 0.5)
    local min_side = max(1, min(bw, bh))

    -- Score 2a: Normalized radial error against bounding ellipse
    local ellipse_sum, ellipse_peak = 0, 0
    -- Score 2b: Mean distance to nearest bounding-box wall
    local box_sum = 0
    for i = 1, n do
        local p = pts[i]
        local ex = (p.x - cx) / rx
        local ey = (p.y - cy) / ry
        local r_err = abs(sqrt(ex * ex + ey * ey) - 1.0)
        ellipse_sum = ellipse_sum + r_err
        if r_err > ellipse_peak then ellipse_peak = r_err end

        local wall_x = min(abs(p.x - min_x), abs(p.x - max_x))
        local wall_y = min(abs(p.y - min_y), abs(p.y - max_y))
        box_sum = box_sum + min(wall_x, wall_y)
    end
    local ellipse_score = ellipse_sum / n
    local box_score = (box_sum / n) / min_side

    -- Score 2c: Triangle fit using 3 dominant corners
    local v1, v2, v3 = findTriangleCorners(pts, cx, cy, diag)
    local base_len = segmentLength(v1.x, v1.y, v2.x, v2.y)
    local height_len = sqrt(pointToSegmentSq(v3.x, v3.y, v1.x, v1.y, v2.x, v2.y))
    local tri_score = math.huge
    if base_len >= diag * 0.45 and height_len >= min_side * 0.35 then
        local tri_sum = 0
        for i = 1, n do
            local p = pts[i]
            local d1 = pointToSegmentSq(p.x, p.y, v1.x, v1.y, v2.x, v2.y)
            local d2 = pointToSegmentSq(p.x, p.y, v2.x, v2.y, v3.x, v3.y)
            local d3 = pointToSegmentSq(p.x, p.y, v3.x, v3.y, v1.x, v1.y)
            tri_sum = tri_sum + sqrt(min(d1, min(d2, d3)))
        end
        tri_score = (tri_sum / n) / min_side
    end

    if tri_score < 0.11 and tri_score < box_score * 0.85 and tri_score < ellipse_score * 0.85 then
        return sampleClosedPolygon({
            { x = floor(v1.x + 0.5), y = floor(v1.y + 0.5) },
            { x = floor(v2.x + 0.5), y = floor(v2.y + 0.5) },
            { x = floor(v3.x + 0.5), y = floor(v3.y + 0.5) },
        }), "triangle"
    end

    if ellipse_score < 0.22 and ellipse_peak < 0.48 and ellipse_score < box_score * 1.15 then
        return buildEllipse(cx, cy, rx, ry), "ellipse"
    end

    if box_score < 0.16 then
        return buildRectangle(floor(min_x + 0.5), floor(min_y + 0.5), floor(max_x + 0.5), floor(max_y + 0.5)), "rect"
    end

    return nil
end

--- Detect rapid back-and-forth scribble-to-erase gestures while ignoring cursive handwriting.
-- Requires >= 3 sharp reversals (>110 deg), dense overlapping path (>= 2.35x diagonal),
-- and at least 2 genuine right-to-left reversals (not left-to-right cursive writing).
function Recognize.isScribble(pts)
    local n = pts and #pts or 0
    if n < 8 then return false end
    local arc_len, min_x, min_y, max_x, max_y = analyzeStroke(pts)
    local bw, bh = max_x - min_x, max_y - min_y
    local diag = sqrt(bw * bw + bh * bh)
    if diag < 22 or arc_len < diag * 2.35 then
        return false
    end

    -- Simplify gently to filter jitter and count sharp direction reversals
    local filtered = { pts[1] }
    local last = pts[1]
    for i = 2, n do
        if segmentLength(last.x, last.y, pts[i].x, pts[i].y) >= 10 then
            filtered[#filtered + 1] = pts[i]
            last = pts[i]
        end
    end
    if #filtered < 5 then return false end

    local reversals = 0
    local left_moves = 0
    for i = 2, #filtered do
        if filtered[i].x < filtered[i - 1].x - 8 then
            left_moves = left_moves + 1
        end
    end
    for i = 2, #filtered - 1 do
        local a, b, c = filtered[i - 1], filtered[i], filtered[i + 1]
        local ux, uy = b.x - a.x, b.y - a.y
        local vx, vy = c.x - b.x, c.y - b.y
        local lu = sqrt(ux * ux + uy * uy)
        local lv = sqrt(vx * vx + vy * vy)
        if lu >= 8 and lv >= 8 then
            local dot = (ux * vx + uy * vy) / (lu * lv)
            if dot <= -0.35 then -- > 110 deg reversal
                reversals = reversals + 1
            end
        end
    end
    return reversals >= 3 and left_moves >= 2
end

return Recognize
