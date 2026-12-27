--[[--
Spatial Annotation Clustering, Bookmark Sync & Layout Preview Badges
for KOPencil (kopencil.koplugin) — Author: yanllsama.

Groups nearby strokes on the same page into logical annotation clusters,
optionally registers them in KOReader's bookmark list, and provides fallback
margin preview badges when smart EPUB reflow tracking is disabled.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.group_bookmarks
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Geo = require("lib/geometry")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local Screen = Device.screen

local floor, min, max = math.floor, math.min, math.max

local GroupBookmarks = {}
GroupBookmarks.__index = GroupBookmarks

local CLUSTER_MARGIN_PX = 90
local BOOKMARK_TAG      = "[KOPencil]"

function GroupBookmarks.new(owner)
    return setmetatable({
        owner = owner,
        groups = {},
    }, GroupBookmarks)
end

function GroupBookmarks:setGroups(list)
    self.groups = type(list) == "table" and list or {}
    if self.owner then
        self.owner.annotation_groups = self.groups
    end
end

function GroupBookmarks:rebuildFromStrokes(strokes)
    local clusters = {}
    local margin = Screen:scaleBySize(CLUSTER_MARGIN_PX)

    for idx = 1, #(strokes or {}) do
        local st = strokes[idx]
        if st and st.points and #st.points > 0 then
            local box = Geo.computeBounds(st.points)
            if box then
                local joined = nil
                for g = 1, #clusters do
                    local cl = clusters[g]
                    if cl.page == st.page and Geo.boundsNear(cl.bbox, box, margin) then
                        joined = cl
                        break
                    end
                end
                if joined then
                    joined.bbox = Geo.mergeBounds(joined.bbox, box)
                    joined.stroke_indices[#joined.stroke_indices + 1] = idx
                    if (st.datetime or 0) > (joined.datetime or 0) then
                        joined.datetime = st.datetime
                    end
                else
                    clusters[#clusters + 1] = {
                        id = string.format("g_%s_%d", tostring(st.page), idx),
                        page = st.page,
                        bbox = box,
                        stroke_indices = { idx },
                        datetime = st.datetime or os.time(),
                        image_rotation = Screen:getRotationMode(),
                    }
                end
            end
        end
    end

    self:setGroups(clusters)
    return clusters
end

function GroupBookmarks:assignStroke(stroke_idx, stroke)
    if not (stroke and stroke.points and #stroke.points > 0) then return nil end
    local box = Geo.computeBounds(stroke.points)
    if not box then return nil end
    local margin = Screen:scaleBySize(CLUSTER_MARGIN_PX)

    for i = 1, #self.groups do
        local cl = self.groups[i]
        if cl.page == stroke.page and cl.bbox and Geo.boundsNear(cl.bbox, box, margin) then
            cl.bbox = Geo.mergeBounds(cl.bbox, box)
            cl.stroke_indices = cl.stroke_indices or {}
            cl.stroke_indices[#cl.stroke_indices + 1] = stroke_idx
            cl.datetime = stroke.datetime or os.time()
            return cl
        end
    end

    local created = {
        id = string.format("g_%s_%d", tostring(stroke.page), stroke_idx),
        page = stroke.page,
        bbox = box,
        stroke_indices = { stroke_idx },
        datetime = stroke.datetime or os.time(),
        image_rotation = Screen:getRotationMode(),
    }
    self.groups[#self.groups + 1] = created
    return created
end

function GroupBookmarks:getImagesDir()
    local ui = self.owner and self.owner.ui
    local sdr = ui and ui.doc_settings and ui.doc_settings.doc_sidecar_dir
    if not sdr then return nil end
    return sdr .. "/kopencil_previews"
end

function GroupBookmarks:sanitizeBrokenBookmarks()
    local ui = self.owner and self.owner.ui
    local ann = ui and ui.annotation
    if not (ann and ann.annotations) then return 0 end
    local fixed = 0
    for i = #ann.annotations, 1, -1 do
        local item = ann.annotations[i]
        if item and item.drawer and not item.pos0
                and type(item.note) == "string"
                and item.note:sub(1, #BOOKMARK_TAG) == BOOKMARK_TAG then
            item.drawer = nil
            fixed = fixed + 1
        end
    end
    if fixed > 0 and ui.doc_settings and ui.doc_settings.flush then
        pcall(ui.doc_settings.flush, ui.doc_settings)
        logger.info("KOPencil: cleaned", fixed, "bookmark drawer field(s)")
    end
    return fixed
end

function GroupBookmarks:syncAllBookmarks()
    local owner = self.owner
    if not (owner and owner.experimental_bookmark_sync) then return 0 end
    local ui = owner.ui
    local ann = ui and ui.annotation
    if not (ann and ann.annotations) then return 0 end

    self:rebuildFromStrokes(owner.strokes or {})

    -- Remove previous KOPencil auto-bookmarks before re-adding cleanly
    for i = #ann.annotations, 1, -1 do
        local item = ann.annotations[i]
        if item and type(item.note) == "string" and item.note:sub(1, #BOOKMARK_TAG) == BOOKMARK_TAG then
            table.remove(ann.annotations, i)
        end
    end

    local added = 0
    local seen_pages = {}
    for _, cl in ipairs(self.groups) do
        local pg = cl.page
        if pg and not seen_pages[pg] then
            seen_pages[pg] = true
            local page_ref = pg
            if ui.rolling and ui.document and ui.document.getPageXPointer then
                local ok, xp = pcall(ui.document.getPageXPointer, ui.document, pg)
                if ok and xp then page_ref = xp end
            end
            local entry = {
                page = page_ref,
                pageno = tonumber(pg) or 1,
                datetime = os.date("%Y-%m-%d %H:%M:%S", cl.datetime or os.time()),
                note = BOOKMARK_TAG .. " " .. tostring(#(cl.stroke_indices or {})) .. " strokes",
            }
            if ann.addItem then
                pcall(ann.addItem, ann, entry)
            else
                ann.annotations[#ann.annotations + 1] = entry
            end
            added = added + 1
        end
    end

    if ui.doc_settings and ui.doc_settings.flush then
        pcall(ui.doc_settings.flush, ui.doc_settings)
    end
    logger.info("KOPencil: synced", added, "bookmark entries")
    return added
end

function GroupBookmarks:removeAllBookmarks()
    local ui = self.owner and self.owner.ui
    local ann = ui and ui.annotation
    if not (ann and ann.annotations) then return 0 end
    local removed = 0
    for i = #ann.annotations, 1, -1 do
        local item = ann.annotations[i]
        if item and type(item.note) == "string"
                and (item.note:sub(1, #BOOKMARK_TAG) == BOOKMARK_TAG
                    or item.note:sub(1, 8) == "[Pencil]") then
            table.remove(ann.annotations, i)
            removed = removed + 1
        end
    end
    if removed > 0 and ui.doc_settings and ui.doc_settings.flush then
        pcall(ui.doc_settings.flush, ui.doc_settings)
    end
    return removed
end

function GroupBookmarks:renderMarginBadge(bb, group)
    if not (bb and group and group.bbox) then return end
    local sw = Screen:getWidth()
    local sz = Screen:scaleBySize(18)
    local bx = sw - sz - Screen:scaleBySize(4)
    local by = max(Screen:scaleBySize(24), min(Screen:getHeight() - sz - Screen:scaleBySize(24), floor(group.bbox.y0)))
    bb:paintRoundedRect(bx, by, sz, sz, Blitbuffer.COLOR_DARK_GRAY, floor(sz * 0.3))
    bb:paintRect(bx + 3, by + 3, sz - 6, sz - 6, Blitbuffer.COLOR_WHITE)
    group._badge_rect = { x = bx, y = by, w = sz, h = sz }
end

function GroupBookmarks:handleBadgeTap(x, y, page)
    for _, cl in ipairs(self.groups) do
        local r = cl._badge_rect
        if cl.page == page and r and x >= r.x - 12 and x <= r.x + r.w + 12
                and y >= r.y - 12 and y <= r.y + r.h + 12 then
            local _ = self.owner and self.owner.tr or function(s) return s end
            UIManager:show(InfoMessage:new{
                text = _("This page has notes drawn in a different layout or rotation."),
                timeout = 3,
            })
            return true
        end
    end
    return false
end

function GroupBookmarks:clearPreviewDir()
    local dir = self:getImagesDir()
    if not dir then return end
    local attr = lfs.attributes(dir)
    if attr and attr.mode == "directory" then
        for entry in lfs.dir(dir) do
            if entry ~= "." and entry ~= ".." then
                os.remove(dir .. "/" .. entry)
            end
        end
    end
end

return GroupBookmarks
