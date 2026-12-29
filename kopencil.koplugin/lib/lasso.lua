--[[--
Lasso Selection Tool for KOPencil (kopencil.koplugin) — Author: yanllsama.

Allows drawing a freehand loop around strokes on the current page to select them,
then dragging the selection to a new position, recoloring all selected strokes,
or deleting them in one action. Re-anchors moved strokes for EPUB/PDF reflow.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.lasso
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geo = require("lib/geometry")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local LineWidget = require("ui/widget/linewidget")
local PenEngine = require("lib/pen_engine")
local ReflowAnchor = require("lib/reflow_anchor")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local time = require("ui/time")
local Screen = Device.screen

local floor, min, max = math.floor, math.min, math.max

local Lasso = {}
Lasso.__index = Lasso

function Lasso.new(owner)
    return setmetatable({
        owner = owner,
        loop_pts = nil,
        selected_indices = nil,
        selected_bounds = nil,
        dragging = false,
        drag_last_x = 0,
        drag_last_y = 0,
        drag_total_dx = 0,
        drag_total_dy = 0,
        _preview_bounds = nil,
        _rect_origin_x = nil,
        _rect_origin_y = nil,
        _resize_handle = nil, -- "tl" | "tr" | "bl" | "br"
        _resize_anchor_x = nil,
        _resize_anchor_y = nil,
        _resize_orig_bounds = nil,
        _last_refresh_ts = nil,
        _loop_dirty = nil,
    }, Lasso)
end

local function drawDashedBox(bb, b, col, thick, with_handles)
    if not (bb and b) then return end
    local pad = 6
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local x0 = max(0, floor(b.x0 - pad))
    local y0 = max(0, floor(b.y0 - pad))
    local x1 = min(sw - 1, floor(b.x1 + pad))
    local y1 = min(sh - 1, floor(b.y1 + pad))
    local t = thick or 3
    local step = 14
    local dash = 8
    for x = x0, x1, step do
        local w = min(dash, x1 - x + 1)
        bb:paintRectRGB32(x, y0, w, t, col)
        bb:paintRectRGB32(x, max(0, y1 - t + 1), w, t, col)
    end
    for y = y0, y1, step do
        local h = min(dash, y1 - y + 1)
        bb:paintRectRGB32(x0, y, t, h, col)
        bb:paintRectRGB32(max(0, x1 - t + 1), y, t, h, col)
    end
    if with_handles then
        local hs = 12
        local half = floor(hs * 0.5)
        local corners = {
            { x0, y0 }, { x1, y0 }, { x0, y1 }, { x1, y1 },
        }
        for _, c in ipairs(corners) do
            local hx = max(0, min(sw - hs, c[1] - half))
            local hy = max(0, min(sh - hs, c[2] - half))
            bb:paintRectRGB32(hx, hy, hs, hs, col)
            bb:paintRectRGB32(hx + 2, hy + 2, hs - 4, hs - 4, Blitbuffer.COLOR_WHITE)
        end
    end
end

-- Ray-casting point-in-polygon test
local function pointInPolygon(px, py, poly)
    local n = #poly
    if n < 3 then return false end
    local inside = false
    local j = n
    for i = 1, n do
        local xi, yi = poly[i].x, poly[i].y
        local xj, yj = poly[j].x, poly[j].y
        local intersect = ((yi > py) ~= (yj > py))
            and (px < (xj - xi) * (py - yi) / ((yj - yi) ~= 0 and (yj - yi) or 1e-9) + xi)
        if intersect then inside = not inside end
        j = i
    end
    return inside
end

function Lasso:hasSelection()
    return self.selected_indices ~= nil and #self.selected_indices > 0
end

function Lasso:clear(repaint, force_repaint)
    local had_visual = force_repaint or self:hasSelection()
        or (self.loop_pts ~= nil) or (self._preview_bounds ~= nil) or (self._loop_dirty ~= nil)
    self.loop_pts = nil
    self.selected_indices = nil
    self.selected_bounds = nil
    self.dragging = false
    self.drag_total_dx = 0
    self.drag_total_dy = 0
    self._preview_bounds = nil
    self._rect_origin_x = nil
    self._rect_origin_y = nil
    self._resize_handle = nil
    self._resize_orig_bounds = nil
    self._loop_dirty = nil
    if repaint and had_visual and self.owner and self.owner.view and Screen and Screen.bb then
        self.owner.view:paintTo(Screen.bb, 0, 0)
        Screen:refreshUI(0, 0, Screen:getWidth(), Screen:getHeight())
    elseif repaint and had_visual and self.owner and self.owner.view then
        UIManager:setDirty(self.owner.view, "ui")
    end
end

function Lasso:pointInSelection(x, y)
    local b = self.selected_bounds
    if not b then return false end
    local pad = 16
    return x >= b.x0 - pad and x <= b.x1 + pad and y >= b.y0 - pad and y <= b.y1 + pad
end

function Lasso:hitResizeHandle(x, y)
    local b = self.selected_bounds
    if not b then return nil end
    local pad = 6
    local hit_r = 26
    local corners = {
        { id = "tl", cx = b.x0 - pad, cy = b.y0 - pad, ax = b.x1, ay = b.y1 },
        { id = "tr", cx = b.x1 + pad, cy = b.y0 - pad, ax = b.x0, ay = b.y1 },
        { id = "bl", cx = b.x0 - pad, cy = b.y1 + pad, ax = b.x1, ay = b.y0 },
        { id = "br", cx = b.x1 + pad, cy = b.y1 + pad, ax = b.x0, ay = b.y0 },
    }
    for _, c in ipairs(corners) do
        if math.abs(x - c.cx) <= hit_r and math.abs(y - c.cy) <= hit_r then
            return c.id, c.ax, c.ay
        end
    end
    return nil
end

function Lasso:scaleSelected(orig_b, new_b)
    local owner = self.owner
    if not (owner and self.selected_indices and orig_b and new_b) then return end
    local ow = max(1, orig_b.x1 - orig_b.x0)
    local oh = max(1, orig_b.y1 - orig_b.y0)
    local nw = max(12, new_b.x1 - new_b.x0)
    local nh = max(12, new_b.y1 - new_b.y0)
    local sx = nw / ow
    local sy = nh / oh
    for _, idx in ipairs(self.selected_indices) do
        local st = owner.strokes[idx]
        if st and st.points then
            for i = 1, #st.points do
                st.points[i].x = floor(new_b.x0 + (st.points[i].x - orig_b.x0) * sx + 0.5)
                st.points[i].y = floor(new_b.y0 + (st.points[i].y - orig_b.y0) * sy + 0.5)
            end
            st._reflow_key = nil
            st._reflow_resolved = nil
        end
    end
    self.selected_bounds = { x0 = new_b.x0, y0 = new_b.y0, x1 = new_b.x1, y1 = new_b.y1 }
end

function Lasso:begin(x, y)
    -- 1. Check 4 corner resize handles first!
    if self:hasSelection() then
        local hid, ax, ay = self:hitResizeHandle(x, y)
        if hid then
            self._resize_handle = hid
            self._resize_anchor_x = ax
            self._resize_anchor_y = ay
            self._resize_orig_bounds = {
                x0 = self.selected_bounds.x0, y0 = self.selected_bounds.y0,
                x1 = self.selected_bounds.x1, y1 = self.selected_bounds.y1,
            }
            self._preview_bounds = {
                x0 = self.selected_bounds.x0, y0 = self.selected_bounds.y0,
                x1 = self.selected_bounds.x1, y1 = self.selected_bounds.y1,
            }
            self._last_refresh_ts = time.now()
            return true
        end
    end
    -- 2. If user touches inside existing selection box, start dragging it!
    if self:hasSelection() and self:pointInSelection(x, y) then
        self.dragging = true
        self.drag_last_x = x
        self.drag_last_y = y
        self.drag_total_dx = 0
        self.drag_total_dy = 0
        self._preview_bounds = {
            x0 = self.selected_bounds.x0, y0 = self.selected_bounds.y0,
            x1 = self.selected_bounds.x1, y1 = self.selected_bounds.y1,
        }
        self._last_refresh_ts = time.now()
        return true
    end
    self:clear(false)
    local is_rect = (self.owner and self.owner.lasso_mode == "rect")
    if is_rect then
        self._rect_origin_x = x
        self._rect_origin_y = y
        self._preview_bounds = { x0 = x, y0 = y, x1 = x, y1 = y }
        self._last_refresh_ts = time.now()
        return true
    end
    self.loop_pts = { { x = x, y = y } }
    self._loop_dirty = { x0 = x - 4, y0 = y - 4, x1 = x + 4, y1 = y + 4 }
    self._last_refresh_ts = time.now()
    return true
end

function Lasso:move(x, y)
    if self._resize_handle and self._resize_anchor_x and self._resize_anchor_y then
        local ax, ay = self._resize_anchor_x, self._resize_anchor_y
        self._preview_bounds = {
            x0 = min(ax, x), y0 = min(ay, y),
            x1 = max(ax, x), y1 = max(ay, y),
        }
        local now = time.now()
        if Screen and Screen.bb and (not self._last_refresh_ts or time.to_ms(now - self._last_refresh_ts) >= 70) then
            self._last_refresh_ts = now
            drawDashedBox(Screen.bb, self._preview_bounds, Blitbuffer.ColorRGB32(0x0E, 0xA5, 0xE9, 0xFF), 2, true)
            local rect = Geo.clampRect(self._preview_bounds.x0, self._preview_bounds.y0, self._preview_bounds.x1, self._preview_bounds.y1, 14, Screen:getWidth(), Screen:getHeight())
            if rect then Screen:refreshFast(rect.x, rect.y, rect.w, rect.h) end
        end
        return
    end
    if self._rect_origin_x and self._rect_origin_y then
        self._preview_bounds = {
            x0 = min(self._rect_origin_x, x), y0 = min(self._rect_origin_y, y),
            x1 = max(self._rect_origin_x, x), y1 = max(self._rect_origin_y, y),
        }
        local now = time.now()
        if Screen and Screen.bb and (not self._last_refresh_ts or time.to_ms(now - self._last_refresh_ts) >= 65) then
            self._last_refresh_ts = now
            drawDashedBox(Screen.bb, self._preview_bounds, Blitbuffer.ColorRGB32(0x0E, 0xA5, 0xE9, 0xFF), 2)
            local rect = Geo.clampRect(self._preview_bounds.x0, self._preview_bounds.y0, self._preview_bounds.x1, self._preview_bounds.y1, 10, Screen:getWidth(), Screen:getHeight())
            if rect then Screen:refreshFast(rect.x, rect.y, rect.w, rect.h) end
        end
        return
    end
    if self._resize_handle then
        local orig_b = self._resize_orig_bounds
        local new_b = self._preview_bounds
        self._resize_handle = nil
        self._resize_orig_bounds = nil
        self._preview_bounds = nil
        if orig_b and new_b and ((new_b.x1 - new_b.x0) >= 12 and (new_b.y1 - new_b.y0) >= 12) then
            self:scaleSelected(orig_b, new_b)
            if owner.smart_epub_reflow and owner.ui and (owner.ui.rolling or owner.ui.paging) then
                for _, idx in ipairs(self.selected_indices or {}) do
                    local st = owner.strokes[idx]
                    if st then
                        st.anchor = ReflowAnchor.capture(owner.ui, st, nil)
                        st._reflow_key = nil
                        st._reflow_resolved = nil
                    end
                end
            end
            owner._groups:rebuildFromStrokes(owner.strokes)
            owner:scheduleDeferredSave()
        end
        if owner.view and Screen and Screen.bb then
            owner.view:paintTo(Screen.bb, 0, 0)
            Screen:refreshUI(0, 0, Screen:getWidth(), Screen:getHeight())
        elseif owner.view then
            UIManager:setDirty(owner.view, "ui")
        end
        return
    end

    if self.dragging then
        local dx = x - self.drag_last_x
        local dy = y - self.drag_last_y
        if dx == 0 and dy == 0 then return end
        self.drag_last_x = x
        self.drag_last_y = y
        self.drag_total_dx = self.drag_total_dx + dx
        self.drag_total_dy = self.drag_total_dy + dy
        if self._preview_bounds then
            self._preview_bounds.x0 = self._preview_bounds.x0 + dx
            self._preview_bounds.x1 = self._preview_bounds.x1 + dx
            self._preview_bounds.y0 = self._preview_bounds.y0 + dy
            self._preview_bounds.y1 = self._preview_bounds.y1 + dy
        end
        -- Ultra-fast e-ink drag: draw ONLY a light dashed ghost outline every ~75ms,
        -- never repaint the whole book until stylus lifts!
        local now = time.now()
        if Screen and Screen.bb and self._preview_bounds and (not self._last_refresh_ts or time.to_ms(now - self._last_refresh_ts) >= 75) then
            self._last_refresh_ts = now
            drawDashedBox(Screen.bb, self._preview_bounds, Blitbuffer.ColorRGB32(0x0E, 0xA5, 0xE9, 0xFF), 2)
            local rect = Geo.clampRect(self._preview_bounds.x0, self._preview_bounds.y0, self._preview_bounds.x1, self._preview_bounds.y1, 10, Screen:getWidth(), Screen:getHeight())
            if rect then
                Screen:refreshFast(rect.x, rect.y, rect.w, rect.h)
            end
        end
        return
    end
    if not self.loop_pts then return end
    local prev = self.loop_pts[#self.loop_pts]
    if Geo.manhattan(prev.x, prev.y, x, y) < 4 then return end
    self.loop_pts[#self.loop_pts + 1] = { x = x, y = y }
    if Screen and Screen.bb then
        -- Crisp, clearly visible dashed lasso path while drawing
        if #self.loop_pts % 2 == 0 then
            PenEngine.drawSegment(Screen.bb, prev.x, prev.y, x, y, 3, Blitbuffer.COLOR_BLACK, PenEngine.STYLE_FINELINER, 1.0, false)
            self._loop_dirty = Geo.mergeBounds(self._loop_dirty, {
                x0 = min(prev.x, x) - 4, y0 = min(prev.y, y) - 4,
                x1 = max(prev.x, x) + 4, y1 = max(prev.y, y) + 4,
            })
            local now = time.now()
            if self._loop_dirty and (not self._last_refresh_ts or time.to_ms(now - self._last_refresh_ts) >= 24) then
                self._last_refresh_ts = now
                local rect = Geo.clampRect(self._loop_dirty.x0, self._loop_dirty.y0, self._loop_dirty.x1, self._loop_dirty.y1, 4, Screen:getWidth(), Screen:getHeight())
                if rect then Screen:refreshFast(rect.x, rect.y, rect.w, rect.h) end
                self._loop_dirty = nil
            end
        end
    end
end

function Lasso:translateSelected(dx, dy)
    local owner = self.owner
    if not (owner and self.selected_indices) then return end
    for _, idx in ipairs(self.selected_indices) do
        local st = owner.strokes[idx]
        if st and st.points then
            for i = 1, #st.points do
                st.points[i].x = st.points[i].x + dx
                st.points[i].y = st.points[i].y + dy
            end
            st._reflow_key = nil
            st._reflow_resolved = nil
        end
    end
    if self.selected_bounds then
        self.selected_bounds.x0 = self.selected_bounds.x0 + dx
        self.selected_bounds.x1 = self.selected_bounds.x1 + dx
        self.selected_bounds.y0 = self.selected_bounds.y0 + dy
        self.selected_bounds.y1 = self.selected_bounds.y1 + dy
    end
end

function Lasso:finish()
    local owner = self.owner
    if not owner then return end

    if self._resize_handle then
        local orig_b = self._resize_orig_bounds
        local new_b = self._preview_bounds
        self._resize_handle = nil
        self._resize_orig_bounds = nil
        self._preview_bounds = nil
        if orig_b and new_b and ((new_b.x1 - new_b.x0) >= 12 and (new_b.y1 - new_b.y0) >= 12) then
            self:scaleSelected(orig_b, new_b)
            if owner.smart_epub_reflow and owner.ui and (owner.ui.rolling or owner.ui.paging) then
                for _, idx in ipairs(self.selected_indices or {}) do
                    local st = owner.strokes[idx]
                    if st then
                        st.anchor = ReflowAnchor.capture(owner.ui, st, nil)
                        st._reflow_key = nil
                        st._reflow_resolved = nil
                    end
                end
            end
            owner._groups:rebuildFromStrokes(owner.strokes)
            owner:scheduleDeferredSave()
        end
        if owner.view and Screen and Screen.bb then
            owner.view:paintTo(Screen.bb, 0, 0)
            Screen:refreshUI(0, 0, Screen:getWidth(), Screen:getHeight())
        elseif owner.view then
            UIManager:setDirty(owner.view, "ui")
        end
        return
    end

    if self.dragging then
        self.dragging = false
        self._preview_bounds = nil
        if self.drag_total_dx ~= 0 or self.drag_total_dy ~= 0 then
            -- Apply total translation ONCE on lift for instant, lag-free e-ink movement!
            self:translateSelected(self.drag_total_dx, self.drag_total_dy)
            if owner.smart_epub_reflow and owner.ui and (owner.ui.rolling or owner.ui.paging) then
                for _, idx in ipairs(self.selected_indices or {}) do
                    local st = owner.strokes[idx]
                    if st then
                        st.anchor = ReflowAnchor.capture(owner.ui, st, nil)
                        st._reflow_key = nil
                        st._reflow_resolved = nil
                    end
                end
            end
            owner._store:recordMove(self.selected_indices, self.drag_total_dx, self.drag_total_dy)
            owner._groups:rebuildFromStrokes(owner.strokes)
            owner:scheduleDeferredSave()
            if owner.view and Screen and Screen.bb then
                owner.view:paintTo(Screen.bb, 0, 0)
                Screen:refreshUI(0, 0, Screen:getWidth(), Screen:getHeight())
            elseif owner.view then
                UIManager:setDirty(owner.view, "ui")
            end
        else
            -- Tapped inside existing selection -> open action menu
            self:showActionMenu()
        end
        return
    end

    local rect_box = nil
    if self._rect_origin_x and self._rect_origin_y then
        rect_box = self._preview_bounds
        self._rect_origin_x = nil
        self._rect_origin_y = nil
        self._preview_bounds = nil
        if not rect_box or ((rect_box.x1 - rect_box.x0) < 10 and (rect_box.y1 - rect_box.y0) < 10) then
            self:clear(true, true)
            return
        end
    end

    local poly = self.loop_pts
    self.loop_pts = nil
    if not rect_box and (not poly or #poly < 4) then
        self:clear(true, true)
        return
    end

    local page = owner:getCurrentPage()
    local use_reflow = (owner.smart_epub_reflow and owner.ui and (owner.ui.rolling or owner.ui.paging))
    local layout_key = use_reflow and ReflowAnchor.getLayoutKey(owner.ui) or nil
    local view_key = use_reflow and ReflowAnchor.getViewKey(owner.ui, page, layout_key) or nil

    local picked = {}
    local merged_b = nil
    for idx = 1, #owner.strokes do
        local st = owner.strokes[idx]
        if st then
            local pts = nil
            if use_reflow and st.anchor then
                if ReflowAnchor.isStrokeOnPage(owner.ui, st, page, layout_key) then
                    local res = ReflowAnchor.resolveStroke(owner.ui, st, page, view_key, layout_key, true)
                    if res then pts = res.points end
                end
            elseif st.page == page then
                pts = st.points
            end
            if pts and #pts > 0 then
                local matched = false
                if rect_box then
                    local sb = Geo.computeBounds(pts)
                    if sb and Geo.boundsNear(rect_box, sb, 4) then
                        matched = true
                    end
                else
                    local inside_cnt = 0
                    local step = max(1, floor(#pts / 12))
                    local checked = 0
                    for i = 1, #pts, step do
                        checked = checked + 1
                        if pointInPolygon(pts[i].x, pts[i].y, poly) then
                            inside_cnt = inside_cnt + 1
                        end
                    end
                    matched = (checked > 0 and (inside_cnt / checked) >= 0.45)
                end
                if matched then
                    if pts ~= st.points then
                        local copy = {}
                        for i = 1, #pts do copy[i] = { x = pts[i].x, y = pts[i].y } end
                        st.points = copy
                    end
                    picked[#picked + 1] = idx
                    merged_b = Geo.mergeBounds(merged_b, Geo.computeBounds(st.points))
                end
            end
        end
    end

    if #picked == 0 then
        self:clear(true, true)
        return
    end

    self.selected_indices = picked
    self.selected_bounds = merged_b
    -- Immediately repaint & refresh so the selection frame is clearly visible BEFORE menu opens!
    if owner.view and Screen and Screen.bb then
        owner.view:paintTo(Screen.bb, 0, 0)
        Screen:refreshUI(0, 0, Screen:getWidth(), Screen:getHeight())
    elseif owner.view then
        UIManager:setDirty(owner.view, "ui")
    end
    self:showActionMenu()
end

function Lasso:recolorSelected(color, color_name)
    local owner = self.owner
    if not (owner and self:hasSelection()) then return end
    for _, idx in ipairs(self.selected_indices) do
        local st = owner.strokes[idx]
        if st then
            st.color = color
            st.color_name = color_name
            st.color_hex = (type(color_name) == "string" and color_name:sub(1, 1) == "#") and color_name or nil
            st.draw_color = owner:resolveStrokeColor(color, color_name)
            st.draw_chromatic = PenEngine.isChromatic(st.draw_color)
            st._reflow_key = nil
            st._reflow_resolved = nil
        end
    end
    owner:scheduleDeferredSave()
    self:clear(true, true)
    if owner.view then
        UIManager:setDirty(owner.view, "ui")
    end
end

function Lasso:deleteSelected()
    local owner = self.owner
    if not (owner and self:hasSelection()) then return end
    table.sort(self.selected_indices)
    local removed = {}
    for i = #self.selected_indices, 1, -1 do
        local ridx = self.selected_indices[i]
        if owner.strokes[ridx] then
            removed[#removed + 1] = table.remove(owner.strokes, ridx)
        end
    end
    owner._store:rebuildIndex()
    if #removed > 0 then
        owner._store:recordDeletion(removed)
        owner._groups:rebuildFromStrokes(owner.strokes)
        owner:scheduleDeferredSave()
    end
    self:clear(true)
end

function Lasso:showActionMenu()
    local owner = self.owner
    if not (owner and self:hasSelection()) then return end
    local _ = owner.tr or function(s) return s end
    local sc = function(v) return Screen:scaleBySize(v) end
    local sw, sh = Screen:getWidth(), Screen:getHeight()

    local SOFT_BORDER = Blitbuffer.Color8(0xC2)
    local HAIRLINE    = Blitbuffer.Color8(0xDC)
    local SOFT_BG     = Blitbuffer.Color8(0xF0)
    local DARK_TXT    = Blitbuffer.Color8(0x1E)
    local ACCENT_COL  = Blitbuffer.ColorRGB32(0x0E, 0xA5, 0xE9, 0xFF)
    local DANGER_COL  = Blitbuffer.ColorRGB32(0xDC, 0x26, 0x26, 0xFF)

    local pad      = sc(18)
    local card_w   = min(sw - sc(32), sc(460))
    local inner_w  = card_w - pad * 2
    local title_f  = Font:getFace("cfont", 18)
    local btn_f    = Font:getFace("cfont", 16)
    local close_f  = Font:getFace("cfont", 20)

    local hit_targets = {}
    local dlg

    local function registerHit(widget, cb)
        local orig_paint = widget.paintTo
        widget.paintTo = function(w, bb, x, y)
            if orig_paint then orig_paint(w, bb, x, y) end
            local d = w.dimen or (w.getSize and w:getSize())
            if d and d.w and d.h then
                w._hit_rect = { x = x, y = y, w = d.w, h = d.h }
            end
        end
        hit_targets[#hit_targets + 1] = { widget = widget, callback = cb }
        return widget
    end

    local function makePill(label, w, h, bg_col, txt_col, border_col, cb)
        local fr = FrameContainer:new{
            bordersize = border_col and 1 or 0,
            color = border_col or bg_col,
            background = bg_col,
            radius = floor(h * 0.5),
            padding = 0,
            dimen = Geom:new{ w = w, h = h },
            [1] = CenterContainer:new{
                dimen = Geom:new{ w = w - (border_col and 2 or 0), h = h - (border_col and 2 or 0) },
                [1] = TextWidget:new{
                    text = label,
                    face = btn_f,
                    bold = true,
                    fgcolor = txt_col,
                    max_width = w - sc(12),
                },
            },
        }
        return registerHit(fr, cb)
    end

    -- 1. Header: selection count + modern rounded close (x) button
    local close_sz = sc(34)
    local close_btn = FrameContainer:new{
        bordersize = 1,
        color = HAIRLINE,
        background = SOFT_BG,
        radius = floor(close_sz * 0.5),
        padding = 0,
        dimen = Geom:new{ w = close_sz, h = close_sz },
        [1] = CenterContainer:new{
            dimen = Geom:new{ w = close_sz - 2, h = close_sz - 2 },
            [1] = TextWidget:new{ text = "×", face = close_f, bold = true, fgcolor = DARK_TXT },
        },
    }
    registerHit(close_btn, function()
        UIManager:close(dlg)
    end)

    local header_row = HorizontalGroup:new{
        align = "center",
        TextWidget:new{
            text = string.format(_("Selected %d stroke(s) — drag inside box to move"), #self.selected_indices),
            face = title_f,
            bold = true,
            fgcolor = DARK_TXT,
            max_width = inner_w - close_sz - sc(10),
        },
    }
    local title_w = (header_row[1].getSize and header_row[1]:getSize().w) or 0
    local hdr_gap = max(sc(8), inner_w - title_w - close_sz)
    table.insert(header_row, HorizontalSpan:new{ width = hdr_gap })
    table.insert(header_row, close_btn)

    -- 2. Visual Color Swatches (6 most-used colors — circles, no text labels!)
    local colors = owner.available_colors or {}
    local sw_count = min(6, #colors)
    local sw_gap = sc(12)
    local sw_sz = min(sc(46), floor((inner_w - sw_gap * max(0, sw_count - 1)) / max(1, sw_count)))
    local swatch_row = HorizontalGroup:new{ align = "center" }
    for i = 1, sw_count do
        local pc = colors[i]
        if i > 1 then
            table.insert(swatch_row, HorizontalSpan:new{ width = sw_gap })
        end
        local dot = FrameContainer:new{
            bordersize = 1,
            color = Blitbuffer.Color8(0xA8),
            background = pc.color or Blitbuffer.COLOR_BLACK,
            radius = floor(sw_sz * 0.5),
            padding = 0,
            dimen = Geom:new{ w = sw_sz, h = sw_sz },
            [1] = CenterContainer:new{
                dimen = Geom:new{ w = max(1, sw_sz - 2), h = max(1, sw_sz - 2) },
                [1] = HorizontalSpan:new{ width = 1 },
            },
        }
        registerHit(dot, function()
            UIManager:close(dlg)
            self:recolorSelected(pc.color, pc.name)
        end)
        table.insert(swatch_row, dot)
    end

    -- 3. Modern Action Pill Buttons: Move (Drag) | Deselect | Delete Selected
    local act_gap = sc(8)
    local act_h = sc(40)
    local act_w = floor((inner_w - act_gap * 2) / 3)
    local action_row = HorizontalGroup:new{
        align = "center",
        makePill(_("Move (Drag)"), act_w, act_h, ACCENT_COL, Blitbuffer.COLOR_WHITE, nil, function()
            UIManager:close(dlg)
        end),
        HorizontalSpan:new{ width = act_gap },
        makePill(_("Deselect"), act_w, act_h, SOFT_BG, DARK_TXT, HAIRLINE, function()
            UIManager:close(dlg)
            self:clear(true)
        end),
        HorizontalSpan:new{ width = act_gap },
        makePill(_("Delete Selected"), act_w, act_h, DANGER_COL, Blitbuffer.COLOR_WHITE, nil, function()
            UIManager:close(dlg)
            self:deleteSelected()
        end),
    }

    local body = VerticalGroup:new{
        align = "left",
        header_row,
        VerticalSpan:new{ width = sc(14) },
        LineWidget:new{ dimen = Geom:new{ w = inner_w, h = 1 }, background = HAIRLINE },
        VerticalSpan:new{ width = sc(16) },
        CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = sw_sz },
            [1] = swatch_row,
        },
        VerticalSpan:new{ width = sc(18) },
        action_row,
    }

    local card = FrameContainer:new{
        bordersize = 1,
        color = SOFT_BORDER,
        background = Blitbuffer.COLOR_WHITE,
        radius = sc(22),
        padding = pad,
        [1] = body,
    }

    local orig_card_paint = card.paintTo
    card.paintTo = function(w, bb, x, y)
        if orig_card_paint then orig_card_paint(w, bb, x, y) end
        local d = w.dimen or (w.getSize and w:getSize())
        if d then w._card_rect = { x = x, y = y, w = d.w, h = d.h } end
    end

    dlg = InputContainer:new{
        dimen = Geom:new{ w = sw, h = sh },
        modal = true,
        ges_events = {
            TapLassoCard = {
                GestureRange:new{ ges = "tap", range = Geom:new{ x = 0, y = 0, w = sw, h = sh } },
            },
        },
        onTapLassoCard = function(_self, _arg, ges)
            local pos = ges and ges.pos
            if not pos then return true end
            for _, item in ipairs(hit_targets) do
                local r = item.widget and item.widget._hit_rect
                if r and pos.x >= r.x - 6 and pos.x <= r.x + r.w + 6
                        and pos.y >= r.y - 6 and pos.y <= r.y + r.h + 6 then
                    if item.callback then item.callback() end
                    return true
                end
            end
            local cr = card._card_rect
            if cr and (pos.x < cr.x or pos.x > cr.x + cr.w or pos.y < cr.y or pos.y > cr.y + cr.h) then
                UIManager:close(dlg)
            end
            return true
        end,
        [1] = CenterContainer:new{
            dimen = Geom:new{ w = sw, h = sh },
            [1] = card,
        },
    }

    UIManager:show(dlg)
    UIManager:setDirty(dlg, "ui")
end

function Lasso:paintTo(bb)
    local b = self.selected_bounds
    if not (bb and b and self:hasSelection()) then return end
    drawDashedBox(bb, b, Blitbuffer.ColorRGB32(0x0E, 0xA5, 0xE9, 0xFF), 3, true)
end

return Lasso
