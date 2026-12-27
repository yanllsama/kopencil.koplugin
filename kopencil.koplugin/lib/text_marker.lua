--[[--
Native KOReader Text Highlighting & Stylus Highlight Eraser
for KOPencil (kopencil.koplugin) — Author: yanllsama.

Drives KOReader's ReaderHighlight module from stylus input (either via the
Highlight tool or the hardware side button), supporting EPUB rolling XPointers,
PDF paging coordinates, live selection preview, direct highlight or highlight
menu, and stylus eraser removal of saved native highlights.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.text_marker
--]]--

local UIManager = require("ui/uimanager")
local logger = require("logger")

local TextMarker = {}
TextMarker.__index = TextMarker

-- Map KOPencil palette names to KOReader's built-in highlight color names
local NATIVE_COLOR_MAP = {
    Yellow = "yellow",
    Green  = "green",
    Blue   = "blue",
    Red    = "red",
    Orange = "orange",
    Purple = "purple",
    Pink   = "red",
    Cyan   = "blue",
    Gray   = "gray",
    Black  = "gray",
}

function TextMarker.new(owner)
    return setmetatable({
        owner = owner,
        active = false,
        anchor_xp = nil,
        tail_xp = nil,
        preview_page = nil,
    }, TextMarker)
end

function TextMarker:resolveColorKeyword()
    local owner = self.owner
    local ts = owner and owner.tool_settings and (owner.tool_settings.accent or owner.tool_settings.highlighter)
    local cname = ts and ts.color_name
    if cname and NATIVE_COLOR_MAP[cname] then
        return NATIVE_COLOR_MAP[cname]
    end
    return "yellow"
end

function TextMarker:toPagePos(x, y)
    local view = self.owner and self.owner.view
    if view and view.screenToPageTransform then
        return view:screenToPageTransform({ x = x, y = y })
    end
    return { x = x, y = y, page = self.owner:getCurrentPage() }
end

function TextMarker:clearPreview()
    local ui = self.owner and self.owner.ui
    local view = self.owner and self.owner.view
    if view and view.highlight and view.highlight.temp then
        for k in pairs(view.highlight.temp) do
            view.highlight.temp[k] = nil
        end
        UIManager:setDirty((ui and ui.dialog) or view, "ui")
    end
    self.preview_page = nil
end

function TextMarker:paintPreview()
    local ui = self.owner and self.owner.ui
    local view = self.owner and self.owner.view
    local rh = ui and ui.highlight
    if not (view and view.highlight and view.highlight.temp and rh and rh.selected_text) then
        return
    end
    local temp = view.highlight.temp
    for k in pairs(temp) do
        temp[k] = nil
    end
    local boxes = rh.selected_text.sboxes or rh.selected_text.pboxes
    local pg = (self.owner and self.owner:getCurrentPage()) or (rh.hold_pos and rh.hold_pos.page) or 1
    if boxes and #boxes > 0 then
        temp[pg] = boxes
        self.preview_page = pg
    end
    UIManager:setDirty((ui and ui.dialog) or view, "ui")
end

function TextMarker:begin(x, y)
    self:cancel()
    local ui = self.owner and self.owner.ui
    local doc = ui and ui.document
    local rh = ui and ui.highlight
    if not (doc and rh) then return false end

    local ppos = self:toPagePos(x, y)
    if not ppos then return false end

    rh.hold_pos = ppos
    rh.holdpan_pos = ppos
    self.active = true
    self.anchor_xp = nil
    self.tail_xp = nil

    local ok, word = pcall(doc.getWordFromPosition, doc, ppos)
    if ok and word and word.pos0 and word.pos1 then
        self.anchor_xp = word.pos0
        self.tail_xp = word.pos1
        rh.selected_text_start_xpointer = word.pos0
        rh.selected_text_end_xpointer = word.pos1
        rh.selected_text = {
            text   = word.word or "",
            pos0   = word.pos0,
            pos1   = word.pos1,
            sboxes = word.sbox and { word.sbox } or {},
            pboxes = word.pbox and { word.pbox } or {},
            color  = self:resolveColorKeyword(),
            drawer = "lighten",
        }
        self:paintPreview()
    else
        rh.selected_text = nil
    end
    return true
end

function TextMarker:extend(x, y)
    if not self.active then return false end
    local ui = self.owner and self.owner.ui
    local doc = ui and ui.document
    local rh = ui and ui.highlight
    if not (doc and rh and rh.hold_pos) then return false end

    local ppos = self:toPagePos(x, y)
    if not ppos then return false end
    rh.holdpan_pos = ppos

    local sel = nil
    if ui.rolling and self.anchor_xp then
        local ok_w, word = pcall(doc.getWordFromPosition, doc, ppos)
        if ok_w and word and word.pos1 then
            if word.pos1 == self.tail_xp then
                return true
            end
            self.tail_xp = word.pos1
            rh.selected_text_end_xpointer = word.pos1
        end
        if self.tail_xp then
            local ok_t, txt = pcall(doc.getTextFromXPointers, doc, self.anchor_xp, self.tail_xp, false)
            if ok_t and type(txt) == "string" then
                local ok_b, boxes = pcall(doc.getScreenBoxesFromPositions, doc, self.anchor_xp, self.tail_xp, true)
                sel = {
                    text   = txt,
                    pos0   = self.anchor_xp,
                    pos1   = self.tail_xp,
                    sboxes = ok_b and boxes or {},
                    pboxes = ok_b and boxes or {},
                }
            elseif ok_t and type(txt) == "table" then
                sel = txt
            end
        end
    end

    if not sel or not sel.pos0 then
        local ok_p, res = pcall(doc.getTextFromPositions, doc, rh.hold_pos, ppos)
        if ok_p and res and res.pos0 and res.pos1 then
            sel = res
        end
    end

    if sel and sel.pos0 and sel.pos1 then
        rh.selected_text = {
            text   = sel.text or "",
            pos0   = sel.pos0,
            pos1   = sel.pos1,
            sboxes = sel.sboxes or {},
            pboxes = sel.pboxes or {},
            color  = self:resolveColorKeyword(),
            drawer = "lighten",
        }
        self:paintPreview()
        return true
    end
    return false
end

function TextMarker:commit()
    if not self.active then return false end
    self.active = false
    self.anchor_xp = nil
    self.tail_xp = nil

    local ui = self.owner and self.owner.ui
    local rh = ui and ui.highlight
    local valid = rh and rh.selected_text and rh.selected_text.pos0 and rh.selected_text.pos1
    local want_menu = (self.owner.highlight_after_action == "menu")

    if not valid then
        self:clearPreview()
        if rh and rh.clear then pcall(rh.clear, rh) end
        return false
    end

    if want_menu and rh.onShowHighlightMenu then
        -- Keep temporary selection visible while the highlight menu is open, then clear on close
        local ok_m, err_m = pcall(rh.onShowHighlightMenu, rh)
        if not ok_m then
            logger.warn("KOPencil: onShowHighlightMenu failed:", tostring(err_m))
            self:clearPreview()
            return false
        end
        local dlg = rh.highlight_dialog
        if dlg and not dlg._kop_clean_wrapped then
            dlg._kop_clean_wrapped = true
            local orig_close = dlg.onCloseWidget
            local marker_ref = self
            dlg.onCloseWidget = function(d_self, ...)
                local r = orig_close and orig_close(d_self, ...)
                marker_ref:clearPreview()
                return r
            end
        elseif not dlg then
            self:clearPreview()
        end
        return true
    end

    self:clearPreview()
    local ok_s, err_s = pcall(rh.saveHighlight, rh, false)
    if not ok_s then
        logger.warn("KOPencil: saveHighlight failed:", tostring(err_s))
    end
    if rh.onClose then
        pcall(rh.onClose, rh)
    elseif rh.clear then
        pcall(rh.clear, rh)
    end
    if ui.view then
        UIManager:setDirty(ui.view, "ui")
    end
    return ok_s
end

function TextMarker:cancel()
    if self.preview_page ~= nil then
        self:clearPreview()
    end
    self.active = false
    self.anchor_xp = nil
    self.tail_xp = nil
end

--- Erase a KOReader native text highlight under screen coordinates (x, y), if present.
function TextMarker:eraseAtScreenPoint(x, y)
    local ui = self.owner and self.owner.ui
    local ann = ui and ui.annotation
    local rh = ui and ui.highlight
    if not (ann and ann.annotations and #ann.annotations > 0) then
        return false
    end

    local pt = self:toPagePos(x, y)
    if not pt then return false end

    for idx = #ann.annotations, 1, -1 do
        local item = ann.annotations[idx]
        if item and item.pos0 and item.pos1 then
            local hit = false
            if item.pboxes and #item.pboxes > 0 then
                for _, box in ipairs(item.pboxes) do
                    if pt.x >= box.x and pt.x <= box.x + box.w
                            and pt.y >= box.y and pt.y <= box.y + box.h then
                        hit = true
                        break
                    end
                end
            elseif ui.document and ui.document.getScreenBoxesFromPositions then
                local ok_b, boxes = pcall(ui.document.getScreenBoxesFromPositions, ui.document, item.pos0, item.pos1, true)
                if ok_b and boxes then
                    for _, box in ipairs(boxes) do
                        local bx, by = box.x or 0, box.y or 0
                        local bw, bh = box.w or 0, box.h or 0
                        if x >= bx and x <= bx + bw and y >= by and y <= by + bh then
                            hit = true
                            break
                        end
                    end
                end
            end
            if hit then
                if rh and rh.deleteHighlight then
                    pcall(rh.deleteHighlight, rh, idx)
                elseif ann.deleteItem then
                    pcall(ann.deleteItem, ann, item)
                else
                    table.remove(ann.annotations, idx)
                end
                if ui.view then
                    UIManager:setDirty(ui.view, "ui")
                end
                return true
            end
        end
    end
    return false
end

return TextMarker
