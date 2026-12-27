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
    self.history[#self.history + 1] = { action = "add", index = idx }
    return idx
end

function StrokeStore:recordDeletion(removed_list)
    if removed_list and #removed_list > 0 then
        self.history[#self.history + 1] = { action = "remove", strokes = removed_list }
    end
end

function StrokeStore:popUndo()
    local count = #self.history
    if count == 0 then return false end
    local entry = self.history[count]
    self.history[count] = nil
    local changed = false
    if entry.action == "add" then
        if entry.index and self.items[entry.index] then
            table.remove(self.items, entry.index)
            changed = true
        elseif #self.items > 0 then
            table.remove(self.items)
            changed = true
        end
    elseif entry.action == "remove" and entry.strokes then
        for i = 1, #entry.strokes do
            self.items[#self.items + 1] = entry.strokes[i]
        end
        changed = true
    end
    if changed then
        self:rebuildIndex()
    end
    return changed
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
