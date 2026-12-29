--[[--
Stroke Store, Page Index & Atomic Persistence for KOPencil (kopencil.koplugin) — Author: yanllsama.

Manages in-memory stroke storage, per-page lookup indexing, undo history,
backward-compatible loading (kopencil_strokes.lua & legacy sidecar files),
and crash-safe atomic disk serialization.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.stroke_store
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local PenEngine = require("lib/pen_engine")
local Storage = require("lib/storage")
local dump = require("dump")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")

local StrokeStore = {}
StrokeStore.__index = StrokeStore

local CURRENT_FILENAME = "kopencil_strokes.lua"
local LEGACY_FILENAME  = "pencil_strokes.lua"
local FORMAT_VERSION   = 3

function StrokeStore.new(owner)
    return setmetatable({
        owner = owner,
        items = {},
        by_page = {},
        history = {},
        redo_history = {},
        loaded = false,
    }, StrokeStore)
end

function StrokeStore:resolveFilePath()
    local ui = self.owner and self.owner.ui
    local sdr = ui and ui.doc_settings and ui.doc_settings.doc_sidecar_dir
    if not sdr then return nil end
    local primary = sdr .. "/" .. CURRENT_FILENAME
    local f = io.open(primary, "r")
    if f then
        f:close()
        return primary
    end
    local fallback = sdr .. "/" .. LEGACY_FILENAME
    local fo = io.open(fallback, "r")
    if fo then
        fo:close()
        return fallback
    end
    return primary
end

function StrokeStore:rebuildIndex()
    local map = {}
    local list = self.items
    for i = 1, #list do
        local pg = list[i].page
        if pg ~= nil then
            local bucket = map[pg]
            if not bucket then
                bucket = {}
                map[pg] = bucket
            end
            bucket[#bucket + 1] = i
        end
    end
    self.by_page = map
    if self.owner then
        self.owner.strokes = self.items
        self.owner.page_strokes = self.by_page
        self.owner.undo_stack = self.history
        self.owner.redo_stack = self.redo_history
    end
end

function StrokeStore:append(stroke)
    local idx = #self.items + 1
    self.items[idx] = stroke
    local pg = stroke.page
    if pg ~= nil then
        local bucket = self.by_page[pg]
        if not bucket then
            bucket = {}
            self.by_page[pg] = bucket
        end
        bucket[#bucket + 1] = idx
    end
    self.history[#self.history + 1] = { action = "add", index = idx, stroke = stroke }
    self.redo_history = {}
    if self.owner then
        self.owner.undo_stack = self.history
        self.owner.redo_stack = self.redo_history
    end
    return idx
end

function StrokeStore:recordDeletion(removed_list)
    if removed_list and #removed_list > 0 then
        self.history[#self.history + 1] = { action = "remove", strokes = removed_list }
        self.redo_history = {}
        if self.owner then
            self.owner.undo_stack = self.history
            self.owner.redo_stack = self.redo_history
        end
    end
end

function StrokeStore:recordMove(indices, dx, dy)
    if not (indices and #indices > 0) then return end
    local moved = {}
    for i = 1, #indices do
        local st = self.items[indices[i]]
        if st then moved[#moved + 1] = st end
    end
    if #moved > 0 then
        self.history[#self.history + 1] = { action = "move", strokes = moved, dx = dx, dy = dy }
        self.redo_history = {}
        if self.owner then
            self.owner.undo_stack = self.history
            self.owner.redo_stack = self.redo_history
        end
    end
end

function StrokeStore:recordReplace(old_strokes, new_strokes)
    if (old_strokes and #old_strokes > 0) or (new_strokes and #new_strokes > 0) then
        self.history[#self.history + 1] = {
            action = "replace",
            old_strokes = old_strokes or {},
            new_strokes = new_strokes or {},
        }
        self.redo_history = {}
        if self.owner then
            self.owner.undo_stack = self.history
            self.owner.redo_stack = self.redo_history
        end
    end
end

function StrokeStore:canUndo()
    return #self.history > 0
end

function StrokeStore:canRedo()
    return #self.redo_history > 0
end

local function removeStrokeByRef(items, st, hint_idx)
    if hint_idx and items[hint_idx] == st then
        table.remove(items, hint_idx)
        return true
    end
    for i = #items, 1, -1 do
        if items[i] == st then
            table.remove(items, i)
            return true
        end
    end
    return false
end

local function shiftStrokes(strokes, dx, dy)
    for _, st in ipairs(strokes or {}) do
        if st and st.points then
            for i = 1, #st.points do
                st.points[i].x = st.points[i].x + dx
                st.points[i].y = st.points[i].y + dy
            end
            st._reflow_key = nil
            st._reflow_resolved = nil
        end
    end
end

function StrokeStore:popUndo()
    local count = #self.history
    if count == 0 then return false end
    local entry = self.history[count]
    self.history[count] = nil
    local changed = false
    if entry.action == "add" then
        if entry.stroke then
            changed = removeStrokeByRef(self.items, entry.stroke, entry.index)
        elseif entry.index and self.items[entry.index] then
            entry.stroke = table.remove(self.items, entry.index)
            changed = true
        elseif #self.items > 0 then
            entry.stroke = table.remove(self.items)
            changed = true
        end
    elseif entry.action == "remove" and entry.strokes then
        for i = 1, #entry.strokes do
            self.items[#self.items + 1] = entry.strokes[i]
        end
        changed = true
    elseif entry.action == "move" and entry.strokes then
        shiftStrokes(entry.strokes, -(entry.dx or 0), -(entry.dy or 0))
        changed = true
    elseif entry.action == "replace" then
        for _, ns in ipairs(entry.new_strokes or {}) do
            removeStrokeByRef(self.items, ns)
        end
        for _, os_st in ipairs(entry.old_strokes or {}) do
            self.items[#self.items + 1] = os_st
        end
        changed = true
    end
    if changed then
        self.redo_history[#self.redo_history + 1] = entry
        self:rebuildIndex()
    end
    return changed
end

function StrokeStore:popRedo()
    local count = #self.redo_history
    if count == 0 then return false end
    local entry = self.redo_history[count]
    self.redo_history[count] = nil
    local changed = false
    if entry.action == "add" and entry.stroke then
        self.items[#self.items + 1] = entry.stroke
        entry.index = #self.items
        changed = true
    elseif entry.action == "remove" and entry.strokes then
        for _, st in ipairs(entry.strokes) do
            removeStrokeByRef(self.items, st)
        end
        changed = true
    elseif entry.action == "move" and entry.strokes then
        shiftStrokes(entry.strokes, entry.dx or 0, entry.dy or 0)
        changed = true
    elseif entry.action == "replace" then
        for _, os_st in ipairs(entry.old_strokes or {}) do
            removeStrokeByRef(self.items, os_st)
        end
        for _, ns in ipairs(entry.new_strokes or {}) do
            self.items[#self.items + 1] = ns
        end
        changed = true
    end
    if changed then
        self.history[#self.history + 1] = entry
        self:rebuildIndex()
    end
    return changed
end

--- Split a stroke's polyline along the swept eraser segment (x1,y1)->(x2,y2) with radius `radius`.
-- Densifies sparse segments (e.g. 2-point straight lines or straight highlighter bars)
-- so fast freehand erasing never skips spots on either pen ink or highlighters.
-- When `band_half` > 0 (wide highlighter band), touching anywhere vertically within
-- `radius + band_half` cuts horizontally by `radius + band_half` so the visible gap
-- after round brush caps matches the exact on-screen eraser ring width!
function StrokeStore.splitPointsAtSegment(pts, x1, y1, x2, y2, radius, band_half)
    if not pts or #pts == 0 then return {}, false end
    local dense = {}
    if #pts == 1 then
        dense[1] = pts[1]
    else
        local step_px = 6
        for i = 1, #pts - 1 do
            local a, b = pts[i], pts[i + 1]
            local dx, dy = b.x - a.x, b.y - a.y
            local dist = math.sqrt(dx * dx + dy * dy)
            local segs = math.max(1, math.floor(dist / step_px))
            local start_j = (i == 1) and 0 or 1
            for j = start_j, segs do
                local t = j / segs
                dense[#dense + 1] = {
                    x = math.floor(a.x + dx * t + 0.5),
                    y = math.floor(a.y + dy * t + 0.5),
                    p = a.p,
                }
            end
        end
    end

    local r = radius or 12
    local bh = band_half or 0
    local r_sq = r * r
    local band_r = r + bh
    local sx, sy = (x2 or x1) - x1, (y2 or y1) - y1
    local seg_sq = sx * sx + sy * sy
    local pieces = {}
    local cur = nil
    local hit_any = false
    for i = 1, #dense do
        local p = dense[i]
        local cx, cy
        if seg_sq <= 1e-6 then
            cx, cy = x1, y1
        else
            local proj = ((p.x - x1) * sx + (p.y - y1) * sy) / seg_sq
            if proj < 0 then proj = 0 elseif proj > 1 then proj = 1 end
            cx, cy = x1 + proj * sx, y1 + proj * sy
        end
        local dx, dy = p.x - cx, p.y - cy
        local inside
        if bh > 0 then
            -- Wide horizontal highlighter band: independent X/Y tolerance compensates for
            -- round brush end-caps and off-center vertical touches!
            inside = (math.abs(dy) <= band_r) and (math.abs(dx) <= band_r)
        else
            inside = (dx * dx + dy * dy) <= r_sq
        end
        if inside then
            hit_any = true
            if cur and #cur >= 2 then
                pieces[#pieces + 1] = cur
            end
            cur = nil
        else
            cur = cur or {}
            cur[#cur + 1] = p
        end
    end
    if cur and #cur >= 2 then
        pieces[#pieces + 1] = cur
    end
    return pieces, hit_any
end

function StrokeStore.splitPointsAtCircle(pts, x, y, radius)
    return StrokeStore.splitPointsAtSegment(pts, x, y, x, y, radius)
end

function StrokeStore:clearPage(page, is_on_page_fn)
    local kept = {}
    local removed = {}
    for i = 1, #self.items do
        local st = self.items[i]
        local match = is_on_page_fn and is_on_page_fn(st, page) or (st.page == page)
        if match then
            removed[#removed + 1] = st
        else
            kept[#kept + 1] = st
        end
    end
    if #removed == 0 then return 0 end
    self.items = kept
    self:rebuildIndex()
    self:recordDeletion(removed)
    return #removed
end

function StrokeStore:clearAll()
    local n = #self.items
    if n == 0 then return 0 end
    self.items = {}
    self.by_page = {}
    self.history = {}
    self.redo_history = {}
    if self.owner then
        self.owner.strokes = self.items
        self.owner.page_strokes = self.by_page
        self.owner.undo_stack = self.history
    end
    return n
end

function StrokeStore:serializeStroke(st)
    return {
        page       = st.page,
        tool       = st.tool,
        pen_style  = st.pen_style,
        width      = st.width,
        alpha      = st.alpha,
        datetime   = st.datetime,
        points     = st.points,
        color_name = st.color_name,
        color_hex  = st.color_hex,
        anchor     = st.anchor,
    }
end

function StrokeStore:hydrateStroke(raw)
    local owner = self.owner
    local tool = raw.tool or "pen"
    local defaults = owner and owner.tool_settings and (owner.tool_settings[tool] or owner.tool_settings.pen) or {}
    local resolved_color = defaults.color or Blitbuffer.COLOR_BLACK

    local hex = raw.color_hex
    if not hex and type(raw.color_name) == "string" and raw.color_name:sub(1, 1) == "#" then
        hex = raw.color_name
    end
    if hex then
        local parsed = PenEngine.hexToColor(hex)
        if parsed then resolved_color = parsed end
    elseif raw.color_name and owner and owner.available_colors then
        for _, entry in ipairs(owner.available_colors) do
            if entry.name == raw.color_name then
                resolved_color = entry.color
                break
            end
        end
    end

    return {
        page       = raw.page,
        tool       = tool,
        pen_style  = raw.pen_style,
        width      = raw.width or defaults.width or 3,
        color      = resolved_color,
        color_name = raw.color_name,
        color_hex  = hex,
        alpha      = raw.alpha or defaults.alpha or 1.0,
        datetime   = raw.datetime,
        points     = raw.points,
        anchor     = raw.anchor,
    }
end

function StrokeStore:load()
    local path = self:resolveFilePath()
    self.items = {}
    self.by_page = {}
    self.history = {}
    self.redo_history = {}

    if not path then
        self.loaded = false
        self:rebuildIndex()
        return nil
    end

    local probe = io.open(path, "r")
    if not probe then
        self.loaded = true
        self:rebuildIndex()
        return nil
    end
    probe:close()

    local payload, recovered = Storage.safeLoadLua(path)
    if payload and type(payload.strokes) == "table" then
        if recovered then
            logger.warn("KOPencil: recovered strokes from backup copy:", path)
        end
        for i = 1, #payload.strokes do
            self.items[i] = self:hydrateStroke(payload.strokes[i])
        end
        self.loaded = true
        self:rebuildIndex()
        logger.info("KOPencil: loaded", #self.items, "strokes from", path)
        return payload.annotation_groups
    end

    logger.warn("KOPencil: could not parse strokes file:", path)
    self:rebuildIndex()
    return nil
end

function StrokeStore:save(groups)
    local path = self:resolveFilePath()
    if not path then return false end
    -- Guard against wiping valid strokes if document closed before load finished
    if #self.items == 0 and not self.loaded then
        return false
    end
    local ui = self.owner and self.owner.ui
    local sdr = ui and ui.doc_settings and ui.doc_settings.doc_sidecar_dir
    if sdr then
        lfs.mkdir(sdr)
    end

    local packed = {}
    for i = 1, #self.items do
        packed[i] = self:serializeStroke(self.items[i])
    end

    local body = "return " .. dump({
        version = FORMAT_VERSION,
        strokes = packed,
        annotation_groups = groups or {},
    })
    local ok, err = Storage.atomicWrite(path, body)
    if not ok then
        logger.err("KOPencil: atomic save failed:", path, tostring(err))
    end
    return ok
end

return StrokeStore
