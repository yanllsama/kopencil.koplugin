--[[--
Expressive High-Performance Pen Engine for KOPencil (kopencil.koplugin) — Author: yanllsama.

Provides 6 distinct pen styles sharing one fast scanline/disc rasterizer so live
drawing, saved page repaints, and live toolbar S-curve previews look identical:
  1. fineliner   - Crisp uniform round nib
  2. ballpoint   - Speed-sensitive width + tapered ends
  3. fountain    - 45-degree expressive nib (thick downstrokes, fine hairlines)
  4. calligraphy - Wide flat angled nib
  5. pencil      - Subtle graphite grain texture
  6. marker      - Clean uniform highlighter (delegates to Wash on full repaint)

Also provides HEX <-> Blitbuffer ColorRGB32 helpers for custom spectrum colors.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.pen_engine
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local bit = require("bit")

local floor, ceil, max, min, abs, sqrt = math.floor, math.ceil, math.max, math.min, math.abs, math.sqrt
local sin, cos, atan2, pi = math.sin, math.cos, math.atan2, math.pi
local bxor = bit.bxor

local PenEngine = {}

PenEngine.STYLE_FINELINER   = "fineliner"
PenEngine.STYLE_BALLPOINT   = "ballpoint"
PenEngine.STYLE_FOUNTAIN    = "fountain"
PenEngine.STYLE_CALLIGRAPHY = "calligraphy"
PenEngine.STYLE_PENCIL      = "pencil"
PenEngine.STYLE_MARKER      = "marker"

PenEngine.STYLES_ORDER = {
    { id = "fineliner",   label_key = "Fineliner" },
    { id = "ballpoint",   label_key = "Ballpoint" },
    { id = "fountain",    label_key = "Fountain" },
    { id = "calligraphy", label_key = "Calligraphy" },
    { id = "pencil",      label_key = "Graphite" },
}

local NIB_ANGLE = -pi / 4 -- 45 deg right-handed nib ("/")

-- Cached disc half-widths per integer radius (avoids repeated sqrt in hot loops)
local disc_cache = {}
local function getDiscSpans(r)
    if r <= 0 then return nil end
    local sp = disc_cache[r]
    if sp then return sp end
    sp = {}
    local r2 = (r + 0.35) * (r + 0.35)
    for dy = -r, r do
        local dx2 = r2 - dy * dy
        if dx2 >= 0 then
            sp[dy] = floor(sqrt(dx2))
        end
    end
    disc_cache[r] = sp
    return sp
end

--- Parse "#RRGGBB" into r, g, b (0..255) and a Blitbuffer ColorRGB32.
function PenEngine.hexToColor(hex)
    if type(hex) ~= "string" then return nil end
    local r, g, b = hex:match("^#?(%x%x)(%x%x)(%x%x)$")
    if not r then return nil end
    local rn, gn, bn = tonumber(r, 16), tonumber(g, 16), tonumber(b, 16)
    return Blitbuffer.ColorRGB32(rn, gn, bn, 0xFF), rn, gn, bn
end

function PenEngine.rgbToHex(r, g, b)
    r = max(0, min(255, floor((r or 0) + 0.5)))
    g = max(0, min(255, floor((g or 0) + 0.5)))
    b = max(0, min(255, floor((b or 0) + 0.5)))
    return string.format("#%02X%02X%02X", r, g, b)
end

function PenEngine.colorToRGB(color)
    if not color then return 0, 0, 0 end
    local ok, r, g, b = pcall(function()
        local c32 = color:getColorRGB32()
        return c32.r, c32.g, c32.b
    end)
    if ok and r and g and b then
        return r, g, b
    end
    return 0, 0, 0
end

local function _checkChromaticInner(color)
    local c32 = color:getColorRGB32()
    return (c32.r ~= c32.g) or (c32.g ~= c32.b)
end

-- Zero-allocation chromatic check (avoids per-segment closure + pcall GC churn)
function PenEngine.isChromatic(color)
    if not color then return false end
    local ok, res = pcall(_checkChromaticInner, color)
    return ok and res or false
end

local function isChromaticColor(color)
    return PenEngine.isChromatic(color)
end

local function paintSpan(bb, x, y, w, h, color, chromatic)
    if w <= 0 or h <= 0 then return end
    if chromatic then
        bb:paintRectRGB32(x, y, w, h, color)
    else
        bb:paintRect(x, y, w, h, color)
    end
end

-- Fast rounded disc stamp
local function stampDisc(bb, cx, cy, width, color, chromatic)
    local w = max(1, floor(width + 0.5))
    if w <= 2 then
        paintSpan(bb, floor(cx), floor(cy), w, w, color, chromatic)
        return
    end
    local r = floor(w * 0.5)
    local spans = getDiscSpans(r)
    local icx, icy = floor(cx + 0.5), floor(cy + 0.5)
    for dy = -r, r do
        local hw = spans[dy]
        if hw then
            paintSpan(bb, icx - hw, icy + dy, hw * 2 + 1, 1, color, chromatic)
        end
    end
end

-- Smooth convex-hull scanline rasterizer for true chisel-nib calligraphy (zero jagged steps!)
local INV_SQRT2 = 0.7071067811865475

local function cross2d(o, a, b)
    return (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x)
end

local function convexHullSmall(pts)
    local n = #pts
    if n <= 3 then return pts end
    -- Insertion sort by (x, y) — fastest for n <= 8 with zero comparator closures
    for i = 2, n do
        local key = pts[i]
        local j = i - 1
        while j >= 1 and (pts[j].x > key.x or (pts[j].x == key.x and pts[j].y > key.y)) do
            pts[j + 1] = pts[j]
            j = j - 1
        end
        pts[j + 1] = key
    end
    local hull = {}
    -- Lower chain
    for i = 1, n do
        local p = pts[i]
        while #hull >= 2 and cross2d(hull[#hull - 1], hull[#hull], p) <= 0 do
            hull[#hull] = nil
        end
        hull[#hull + 1] = p
    end
    -- Upper chain
    local lower_len = #hull
    for i = n - 1, 1, -1 do
        local p = pts[i]
        while #hull > lower_len and cross2d(hull[#hull - 1], hull[#hull], p) <= 0 do
            hull[#hull] = nil
        end
        hull[#hull + 1] = p
    end
    hull[#hull] = nil
    return hull
end

local function fillConvexPolygon(bb, poly, color, chromatic)
    local m = #poly
    if m < 3 then return end
    local min_y, max_y = poly[1].y, poly[1].y
    for i = 2, m do
        local py = poly[i].y
        if py < min_y then min_y = py end
        if py > max_y then max_y = py end
    end
    local y0 = floor(min_y)
    local y1 = ceil(max_y)
    for y = y0, y1 do
        local sy = y + 0.5
        local x_lo, x_hi = math.huge, -math.huge
        for i = 1, m do
            local a = poly[i]
            local b = poly[(i % m) + 1]
            local ay, by = a.y, b.y
            if (ay <= sy and by > sy) or (by <= sy and ay > sy) then
                local ix = a.x + ((sy - ay) / (by - ay)) * (b.x - a.x)
                if ix < x_lo then x_lo = ix end
                if ix > x_hi then x_hi = ix end
            elseif ay == sy and by == sy then
                if a.x < x_lo then x_lo = a.x end
                if b.x < x_lo then x_lo = b.x end
                if a.x > x_hi then x_hi = a.x end
                if b.x > x_hi then x_hi = b.x end
            end
        end
        if x_hi >= x_lo then
            local ix0 = floor(x_lo + 0.5)
            local ix1 = floor(x_hi + 0.5)
            paintSpan(bb, ix0, y, max(1, ix1 - ix0 + 1), 1, color, chromatic)
        end
    end
end

-- Swept 45-degree flat chisel calligraphy segment (silky continuous edges at every angle)
local function drawCalligraphySegment(bb, x1, y1, x2, y2, width, color, chromatic)
    local half_len = max(1.0, width * 0.62)
    local half_thk = max(0.85, width * 0.12)
    -- Nib axis along "/" (45 deg): (+1, -1) / sqrt(2); thickness normal along "\": (+1, +1) / sqrt(2)
    local lx = half_len * INV_SQRT2
    local ly = -half_len * INV_SQRT2
    local tx = half_thk * INV_SQRT2
    local ty = half_thk * INV_SQRT2

    local pts = {
        { x = x1 - lx - tx, y = y1 - ly - ty },
        { x = x1 + lx - tx, y = y1 + ly - ty },
        { x = x1 + lx + tx, y = y1 + ly + ty },
        { x = x1 - lx + tx, y = y1 - ly + ty },
    }
    if abs(x2 - x1) >= 0.5 or abs(y2 - y1) >= 0.5 then
        pts[5] = { x = x2 - lx - tx, y = y2 - ly - ty }
        pts[6] = { x = x2 + lx - tx, y = y2 + ly - ty }
        pts[7] = { x = x2 + lx + tx, y = y2 + ly + ty }
        pts[8] = { x = x2 - lx + tx, y = y2 - ly + ty }
    end

    local hull = convexHullSmall(pts)
    fillConvexPolygon(bb, hull, color, chromatic)
end

-- Textured graphite pencil stamp (deterministic fine grain, never flickers on repaint)
local function stampGraphite(bb, cx, cy, width, color, chromatic)
    local r = max(1, floor(width * 0.55))
    local icx, icy = floor(cx + 0.5), floor(cy + 0.5)
    local r2 = r * r
    for dy = -r, r do
        for dx = -r, r do
            local d2 = dx * dx + dy * dy
            if d2 <= r2 then
                local px, py = icx + dx, icy + dy
                -- Fast deterministic hash for natural paper grain
                local h = bxor(px * 73856093, py * 19349663)
                local edge_factor = (d2 > r2 * 0.55) and 2 or 3
                if (h % 4) < edge_factor then
                    paintSpan(bb, px, py, 1, 1, color, chromatic)
                end
            end
        end
    end
end

-- Direction-sensitive fountain nib factor (0.28..1.0)
local function fountainFactor(dx, dy)
    if dx == 0 and dy == 0 then return 0.75 end
    return 0.28 + 0.72 * abs(sin(atan2(dy, dx) - NIB_ANGLE))
end

-- Speed-sensitive ballpoint factor (faster strokes slightly thinner, natural feel)
local function ballpointFactor(seg_dist)
    if seg_dist <= 3 then return 1.0 end
    if seg_dist >= 32 then return 0.62 end
    return 1.0 - 0.38 * ((seg_dist - 3) / 29)
end

--- Draw a single segment between (x1, y1) and (x2, y2) in the chosen pen style.
-- Used for BOTH live drawing and full stroke rendering so they match seamlessly!
-- Optional `chromatic` boolean skips per-segment color probing in hot drawing loops.
function PenEngine.drawSegment(bb, x1, y1, x2, y2, width, color, style, taper_mult, chromatic)
    local st = style or PenEngine.STYLE_FINELINER
    if chromatic == nil then
        chromatic = isChromaticColor(color)
    end
    local dx = x2 - x1
    local dy = y2 - y1
    local dist = sqrt(dx * dx + dy * dy)
    local base_w = max(1, (width or 3) * (taper_mult or 1.0))

    if st == PenEngine.STYLE_FOUNTAIN then
        base_w = max(1, base_w * fountainFactor(dx, dy) * 1.15)
    elseif st == PenEngine.STYLE_BALLPOINT then
        base_w = max(1, base_w * ballpointFactor(dist))
    end

    if st == PenEngine.STYLE_CALLIGRAPHY then
        drawCalligraphySegment(bb, x1, y1, x2, y2, base_w, color, chromatic)
        return
    end

    if dist < 1 then
        if st == PenEngine.STYLE_PENCIL then
            stampGraphite(bb, x1, y1, base_w, color, chromatic)
        else
            stampDisc(bb, x1, y1, base_w, color, chromatic)
        end
        return
    end

    local step_size
    if st == PenEngine.STYLE_PENCIL then
        step_size = max(1, floor(base_w * 0.28))
    else
        step_size = max(1, floor(base_w * 0.38))
    end
    local steps = ceil(dist / step_size)

    for i = 0, steps do
        local t = i / steps
        local x = x1 + dx * t
        local y = y1 + dy * t
        if st == PenEngine.STYLE_PENCIL then
            stampGraphite(bb, x, y, base_w, color, chromatic)
        else
            stampDisc(bb, x, y, base_w, color, chromatic)
        end
    end
end

-- Normalize raw hardware stylus pressure (Kobo Libra Colour verified range: 464..2800)
-- into a clearly visible, expressive width multiplier (0.40x light touch .. 2.40x firm press).
function PenEngine.pressureScale(pressure)
    if type(pressure) ~= "number" or pressure <= 0 then return 1.0 end
    local norm
    if pressure <= 1.0 then
        norm = pressure
    elseif pressure <= 255 then
        norm = pressure / 255
    else
        norm = max(0, min(1.0, (pressure - 460) / 1850))
    end
    return 0.40 + 2.00 * max(0, min(1.0, norm))
end

--- Render a complete point array in the chosen pen style (with smooth end tapers for ballpoint/fountain).
function PenEngine.renderPoints(bb, pts, width, color, style)
    if not (bb and pts and #pts >= 1) then return end
    local st = style or PenEngine.STYLE_FINELINER
    local chromatic = isChromaticColor(color)
    local n = #pts
    if n == 1 then
        local pm = pts[1].p and PenEngine.pressureScale(pts[1].p) or 1.0
        PenEngine.drawSegment(bb, pts[1].x, pts[1].y, pts[1].x, pts[1].y, width, color, st, pm, chromatic)
        return
    end
    local use_taper = (st == PenEngine.STYLE_BALLPOINT or st == PenEngine.STYLE_FOUNTAIN)
    local taper_len = min(4, floor(n * 0.2))
    for i = 2, n do
        local mult = 1.0
        if use_taper and taper_len >= 1 then
            if i <= taper_len + 1 then
                mult = 0.55 + 0.45 * ((i - 1) / (taper_len + 1))
            elseif i >= n - taper_len then
                mult = 0.45 + 0.55 * ((n - i + 1) / (taper_len + 1))
            end
        end
        if pts[i].p then
            mult = mult * PenEngine.pressureScale(pts[i].p)
        end
        PenEngine.drawSegment(bb, pts[i - 1].x, pts[i - 1].y, pts[i].x, pts[i].y, width, color, st, mult, chromatic)
    end
end

--- Draw a crisp live S-curve preview of any pen style, thickness & color inside rect (x, y, w, h).
function PenEngine.drawPreviewWave(bb, x, y, w, h, style, width, color, is_marker)
    if not (bb and w > 8 and h > 8) then return end
    local pad_x = max(10, floor(w * 0.12))
    local amp = max(4, floor(h * 0.28))
    local cy = y + floor(h * 0.5)
    local steps = 28
    local pts = {}
    for i = 0, steps do
        local u = i / steps
        pts[#pts + 1] = {
            x = x + pad_x + u * (w - pad_x * 2),
            y = cy + sin(u * pi * 2) * amp,
        }
    end
    local preview_w = max(1, min(floor(h * 0.48), width or 3))
    if is_marker or style == PenEngine.STYLE_MARKER then
        local Wash = require("lib/wash")
        Wash.renderHighlighterStroke(bb, pts, max(10, min(floor(h * 0.55), (width or 3) * 3)), color)
    else
        PenEngine.renderPoints(bb, pts, preview_w, color, style)
    end
end

return PenEngine
