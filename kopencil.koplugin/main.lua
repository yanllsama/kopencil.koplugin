--[[--
KOPencil — Stylus Drawing, Highlighting & Smart Reflow Annotation Plugin
for KOReader (kopencil.koplugin) — Author: yanllsama.

Modular, 100% original core architecture:
- lib/stylus_bridge.lua   : Zero-patch stylus & hardware button input bridge
- lib/stroke_store.lua    : Stroke indexing, undo stack & atomic persistence
- lib/text_marker.lua     : Native KOReader text highlighting & highlight eraser
- lib/group_bookmarks.lua : Spatial clustering, bookmark sync & fallback badges
- lib/reflow_anchor.lua   : Smart EPUB & PDF text anchoring & proportional scaling
- lib/pen_engine.lua      : 6 pen styles including smooth chisel-nib calligraphy
- lib/wash.lua            : Single-pass translucent highlighter & night-mode color
- lib/recognize.lua       : Hold-to-straighten & geometric shape recognition
- lib/eraser_ring.lua     : Integer midpoint live eraser ring cursor
- lib/toolbar_ui.lua      : Modern/Classic floating panel & docked strips
- lib/settings_ui.lua     : 5-tab dynamic-color Advanced Settings & About/Updater
- lib/slider.lua          : Smooth e-ink raw-touch width slider

LuaJIT / Lua 5.1 compatible.
@module kopencil.main
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local ColorLabels = require("lib/color_labels")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local EraserRing = require("lib/eraser_ring")
local Features = require("lib/features")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geo = require("lib/geometry")
local Geom = require("ui/geometry")
local GroupBookmarks = require("lib/group_bookmarks")
local I18n = require("lib/i18n")
local ImageWidget = require("ui/widget/imagewidget")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Lasso = require("lib/lasso")
local PageBrowser = require("lib/page_browser")
local PdfExport = require("lib/pdf_export")
local PenCase = require("lib/pen_case")
local PenEngine = require("lib/pen_engine")
local Recognize = require("lib/recognize")
local ReflowAnchor = require("lib/reflow_anchor")
local SettingsUI = require("lib/settings_ui")
local Storage = require("lib/storage")
local StrokeStore = require("lib/stroke_store")
local StylusBridge = require("lib/stylus_bridge")
local TextMarker = require("lib/text_marker")
local TextWidget = require("ui/widget/textwidget")
local ToolbarUI = require("lib/toolbar_ui")
local UIManager = require("ui/uimanager")
local Updater = require("lib/updater")
local Wash = require("lib/wash")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Font = require("ui/font")
local logger = require("logger")
local time = require("ui/time")
local Screen = Device.screen

local floor, ceil, min, max, abs, sqrt = math.floor, math.ceil, math.min, math.max, math.abs, math.sqrt
local cos, sin, pi = math.cos, math.sin, math.pi

local PLUGIN_DIR = DataStorage:getDataDir() .. "/plugins/kopencil.koplugin"
local _ = I18n.createTranslator(PLUGIN_DIR)

local TOOL_PEN         = "pen"
local TOOL_HIGHLIGHTER = "highlighter"
local TOOL_ACCENT      = "accent"
local TOOL_ERASER      = "eraser"
local TOOL_LASSO       = "lasso"

local KOPencil = WidgetContainer:extend{
    name = "kopencil",
    is_doc_only = true,
}

-- 10 immutable preset colors (5 top + 5 bottom)
local PRESET_COLORS = {
    { name = "Black",  color = Blitbuffer.COLOR_BLACK },
    { name = "Gray",   color = Blitbuffer.Color8(0x66) },
    { name = "Red",    color = Blitbuffer.ColorRGB32(0xD9, 0x26, 0x26, 0xFF) },
    { name = "Blue",   color = Blitbuffer.ColorRGB32(0x1D, 0x62, 0xD4, 0xFF) },
    { name = "Green",  color = Blitbuffer.ColorRGB32(0x1E, 0x8E, 0x4E, 0xFF) },
    { name = "Yellow", color = Blitbuffer.ColorRGB32(0xF5, 0xC4, 0x00, 0xFF) },
    { name = "Orange", color = Blitbuffer.ColorRGB32(0xEB, 0x6E, 0x1A, 0xFF) },
    { name = "Purple", color = Blitbuffer.ColorRGB32(0x7A, 0x3E, 0xC8, 0xFF) },
    { name = "Pink",   color = Blitbuffer.ColorRGB32(0xD8, 0x3A, 0x8A, 0xFF) },
    { name = "Cyan",   color = Blitbuffer.ColorRGB32(0x0E, 0x99, 0xB8, 0xFF) },
}

-- ============================================================================
-- Lifecycle & Settings
-- ============================================================================

function KOPencil:init()
    self.tr = _
    self.available_colors = PRESET_COLORS
    self.tool_settings = {
        [TOOL_PEN]         = { width = 3,  color = PRESET_COLORS[1].color, color_name = "Black",  alpha = 1.0 },
        [TOOL_HIGHLIGHTER] = { width = 7,  color = PRESET_COLORS[6].color, color_name = "Yellow", alpha = 0.55 },
        [TOOL_ACCENT]      = { width = 6,  color = PRESET_COLORS[6].color, color_name = "Yellow", alpha = 0.55 },
        [TOOL_ERASER]      = { width = 20, color = Blitbuffer.COLOR_WHITE, color_name = "White",  alpha = 1.0 },
    }
    self.current_tool = TOOL_PEN
    self.current_pen_style = PenEngine.STYLE_FINELINER
    self.active_custom_pen_id = nil
    self.custom_colors = {}

    -- User preferences (defaults)
    self.enabled = true
    self.modern_ui_enabled = true
    self.toolbar_position = "popup"
    self.toolbar_show_undo = true
    self.quick_trigger_enabled = true
    self.quick_trigger_corner = "bottom_right"
    self.smart_epub_reflow = true
    self.clean_highlighter_wash = true
    self.night_mode_true_colors = true
    self.eraser_ring_enabled = true
    self.hold_to_straighten = true
    self.scribble_erase_enabled = true
    self.pressure_sensitivity = false
    self.eraser_mode = "stroke" -- "stroke" | "partial"
    self.lasso_mode = "freehand" -- "freehand" | "rect"
    self.drawings_hidden = false
    self.color_labels = {}
    self.pen_straight_line = false
    self.highlighter_straight_line = false
    self.experimental_color_picker = true
    self.experimental_text_highlight = true
    self.experimental_bookmark_sync = false
    self.highlight_after_action = "direct"
    self.swap_eraser_and_highlighter = false
    self.auto_update_check = false
    self.input_debug_mode = false
    self.reflow_debug_report = false

    -- Runtime state
    self._store = StrokeStore.new(self)
    self._marker = TextMarker.new(self)
    self._groups = GroupBookmarks.new(self)
    self._bridge = StylusBridge.new(self)
    self._lasso = Lasso.new(self)
    self.strokes = self._store.items
    self.page_strokes = self._store.by_page
    self.undo_stack = self._store.history
    self.redo_stack = self._store.redo_history
    self.annotation_groups = self._groups.groups

    self._live_stroke = nil
    self._live_wash = nil
    self._live_dirty = nil
    self._last_refresh_ts = nil
    self._live_session_role = nil
    self._last_pen_x = 0
    self._last_pen_y = 0
    self._erasing_deleted = nil
    self._eraser_ring_state = EraserRing.new()
    self._straighten_timer = nil
    self._straighten_snapped = false
    self._straighten_anchor_x = nil
    self._straighten_anchor_y = nil
    self._straighten_move_ts = nil
    self._hold_picker_timer = nil
    self._hold_origin_x = nil
    self._hold_origin_y = nil
    self._hold_travel = 0
    self._delayed_save_fn = nil
    self._delayed_refresh_fn = nil
    self._pending_color_bounds = nil
    self._erase_dirty_bounds = nil
    self._toolbar_widget = nil
    self._quick_trigger_widget = nil
    self._quick_trigger_badge = nil
    self._quick_trigger_key = nil
    self._touch_zones_ready = false
    self._capturing = false

    self:loadSettings()
    ReflowAnchor.setDebug(self.reflow_debug_report, self:getReflowReportPath())
    Storage.installBookFollow()

    self:onDispatcherRegisterActions()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    if self.view then
        self.view:registerViewModule("kopencil_strokes", self)
        self:installNightModeHighlightHook()
    end
    if self.auto_update_check then
        UIManager:scheduleIn(6, function()
            pcall(Updater.check, self, PLUGIN_DIR, _, true)
        end)
    end
end

function KOPencil:installNightModeHighlightHook()
    local view = self.view
    if not (view and type(view.drawHighlightRect) == "function") then return end
    if view._kopencil_nm_hl_hooked then return end
    view._kopencil_nm_hl_hooked = true
    local orig_draw = view.drawHighlightRect
    local plugin_ref = self
    view.drawHighlightRect = function(v_self, bb, _x, _y, rect, drawer, color, draw_note_mark)
        if plugin_ref and plugin_ref:isEnabled() and plugin_ref.night_mode_true_colors
                and Screen and Screen.night_mode
                and drawer == "lighten" and color
                and bb and bb.getInverse and bb:getInverse() == 0 then
            -- Never use `color ~= nil` on Blitbuffer FFI cdata (triggers __eq metamethod!).
            -- Pre-invert hue-preservingly so hardware night mode shows true highlight colors.
            local ok_c, resolved = pcall(Wash.resolveColor, color, nil, true)
            if ok_c and resolved then
                color = resolved
            end
        end
        return orig_draw(v_self, bb, _x, _y, rect, drawer, color, draw_note_mark)
    end
end

function KOPencil:getVersion()
    return Updater.getCurrentVersion(PLUGIN_DIR)
end

function KOPencil:onDispatcherRegisterActions()
    Dispatcher:registerAction("kopencil_toggle", {
        category = "none",
        event = "KOPencilToggle",
        title = _("KOPencil: Toggle drawing"),
        reader = true,
    })
    Dispatcher:registerAction("kopencil_toolbar", {
        category = "none",
        event = "KOPencilShowToolbar",
        title = _("KOPencil: Open toolbar"),
        reader = true,
    })
    Dispatcher:registerAction("kopencil_settings", {
        category = "none",
        event = "KOPencilOpenSettings",
        title = _("KOPencil: Advanced settings"),
        reader = true,
    })
    if Features.isEnabled("hide_drawings") then
        Dispatcher:registerAction("kopencil_hide_drawings", {
            category = "none",
            event = "KOPencilToggleHideDrawings",
            title = _("KOPencil: Hide/Show drawings"),
            reader = true,
        })
    end
    if Features.isEnabled("annotated_pages_browser") then
        Dispatcher:registerAction("kopencil_next_annotated", {
            category = "none",
            event = "KOPencilNextAnnotatedPage",
            title = _("KOPencil: Next annotated page"),
            reader = true,
        })
        Dispatcher:registerAction("kopencil_prev_annotated", {
            category = "none",
            event = "KOPencilPrevAnnotatedPage",
            title = _("KOPencil: Previous annotated page"),
            reader = true,
        })
    end
end

function KOPencil:onKOPencilToggleHideDrawings()
    self:toggleDrawingsVisibility()
    return true
end

function KOPencil:onKOPencilNextAnnotatedPage()
    PageBrowser.jumpRelative(self, 1, _)
    return true
end

function KOPencil:onKOPencilPrevAnnotatedPage()
    PageBrowser.jumpRelative(self, -1, _)
    return true
end

function KOPencil:onKOPencilToggle()
    self:setEnabled(not self:isEnabled())
    return true
end

function KOPencil:onKOPencilShowToolbar()
    self:showToolbarPanel()
    return true
end

function KOPencil:onKOPencilOpenSettings()
    self:showSettingsDialog()
    return true
end

function KOPencil:loadSettings()
    local saved = G_reader_settings:readSetting("kopencil_settings")
        or G_reader_settings:readSetting("pencil_annotation_settings")
    if type(saved) == "table" then
        local bool_keys = {
            "toolbar_show_undo", "quick_trigger_enabled",
            "smart_epub_reflow", "clean_highlighter_wash", "night_mode_true_colors",
            "eraser_ring_enabled", "hold_to_straighten", "scribble_erase_enabled",
            "pressure_sensitivity", "pen_straight_line",
            "highlighter_straight_line", "experimental_color_picker",
            "experimental_text_highlight", "experimental_bookmark_sync",
            "swap_eraser_and_highlighter", "auto_update_check",
            "input_debug_mode", "reflow_debug_report",
        }
        for _, k in ipairs(bool_keys) do
            if saved[k] ~= nil then self[k] = (saved[k] == true) end
        end
        if saved.eraser_mode then self.eraser_mode = saved.eraser_mode end
        if saved.lasso_mode then self.lasso_mode = saved.lasso_mode end
        if type(saved.color_labels) == "table" then self.color_labels = saved.color_labels end
        if saved.toolbar_position then self.toolbar_position = saved.toolbar_position end
        if saved.quick_trigger_corner then self.quick_trigger_corner = saved.quick_trigger_corner end
        if saved.highlight_after_action then self.highlight_after_action = saved.highlight_after_action end
        if saved.current_tool then self.current_tool = saved.current_tool end
        if saved.current_pen_style then self.current_pen_style = saved.current_pen_style end
        if type(saved.custom_colors) == "table" then self.custom_colors = saved.custom_colors end

        if type(saved.tool_settings) == "table" then
            for tname, tval in pairs(saved.tool_settings) do
                if self.tool_settings[tname] and type(tval) == "table" then
                    if tval.width then self.tool_settings[tname].width = tval.width end
                    if tval.color_name then
                        self.tool_settings[tname].color_name = tval.color_name
                        self.tool_settings[tname].color_hex = tval.color_hex
                        local hex = tval.color_hex or (type(tval.color_name) == "string" and tval.color_name:sub(1, 1) == "#" and tval.color_name or nil)
                        if hex then
                            local c = PenEngine.hexToColor(hex)
                            if c then self.tool_settings[tname].color = c end
                        else
                            for _, pc in ipairs(self.available_colors) do
                                if pc.name == tval.color_name then
                                    self.tool_settings[tname].color = pc.color
                                    break
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    local en = G_reader_settings:readSetting("kopencil_enabled")
    if en == nil then en = G_reader_settings:readSetting("pencil_annotation_enabled") end
    if en ~= nil then self.enabled = (en == true) end
end

function KOPencil:saveSettings()
    local ts_pack = {}
    for tname, ts in pairs(self.tool_settings) do
        ts_pack[tname] = {
            width = ts.width,
            color_name = ts.color_name,
            color_hex = ts.color_hex,
        }
    end
    G_reader_settings:saveSetting("kopencil_enabled", self.enabled)
    G_reader_settings:saveSetting("kopencil_settings", {
        modern_ui_enabled           = self.modern_ui_enabled,
        toolbar_position            = self.toolbar_position,
        toolbar_show_undo           = self.toolbar_show_undo,
        quick_trigger_enabled       = self.quick_trigger_enabled,
        quick_trigger_corner        = self.quick_trigger_corner,
        smart_epub_reflow           = self.smart_epub_reflow,
        clean_highlighter_wash      = self.clean_highlighter_wash,
        night_mode_true_colors      = self.night_mode_true_colors,
        eraser_ring_enabled         = self.eraser_ring_enabled,
        hold_to_straighten          = self.hold_to_straighten,
        scribble_erase_enabled      = self.scribble_erase_enabled,
        pressure_sensitivity        = self.pressure_sensitivity,
        eraser_mode                 = self.eraser_mode,
        lasso_mode                  = self.lasso_mode,
        color_labels                = self.color_labels,
        pen_straight_line           = self.pen_straight_line,
        highlighter_straight_line   = self.highlighter_straight_line,
        experimental_color_picker   = self.experimental_color_picker,
        experimental_text_highlight = self.experimental_text_highlight,
        experimental_bookmark_sync  = self.experimental_bookmark_sync,
        highlight_after_action      = self.highlight_after_action,
        swap_eraser_and_highlighter = self.swap_eraser_and_highlighter,
        auto_update_check           = self.auto_update_check,
        input_debug_mode            = self.input_debug_mode,
        reflow_debug_report         = self.reflow_debug_report,
        current_tool                = self.current_tool,
        current_pen_style           = self.current_pen_style,
        custom_colors               = self.custom_colors,
        tool_settings               = ts_pack,
    })
end

function KOPencil:onReaderReady()
    self._groups:sanitizeBrokenBookmarks()
    local loaded_groups = self._store:load()
    if loaded_groups and #loaded_groups > 0 then
        self._groups:setGroups(loaded_groups)
    else
        self._groups:rebuildFromStrokes(self.strokes)
    end
    if self:isEnabled() then
        self:setupPenInput()
    end
    local pos = self.toolbar_position
    if (pos == "right" or pos == "left" or pos == "top") and self:isEnabled() then
        UIManager:nextTick(function() self:showToolbarPanel() end)
    end
end

function KOPencil:onPageUpdate()
    self:finishLiveStroke(true)
    self._marker:cancel()
    self:cancelDelayedRefresh()
end

function KOPencil:onFlushSettings()
    self:flushPendingSave()
end

function KOPencil:onResume()
    if self:isEnabled() and self._bridge then
        self._bridge:ensureAttached()
    end
end

function KOPencil:onCloseDocument()
    self:finishLiveStroke(true)
    self._marker:cancel()
    self:flushPendingSave()
    self:teardownPenInput()
    if self._toolbar_widget then
        UIManager:close(self._toolbar_widget)
        self._toolbar_widget = nil
    end
end

-- ============================================================================
-- Enable / Disable & Input Registration
-- ============================================================================

function KOPencil:isEnabled()
    return self.enabled == true
end

function KOPencil:setEnabled(flag)
    self.enabled = (flag == true)
    self:saveSettings()
    if self.enabled then
        self:setupPenInput()
    else
        self:teardownPenInput()
        if self._toolbar_widget then
            UIManager:close(self._toolbar_widget)
            self._toolbar_widget = nil
        end
    end
    self:refreshQuickTrigger()
    if self.view then
        UIManager:setDirty(self.view, "ui")
    end
end

function KOPencil:setupPenInput()
    self._bridge:attach()
    if self._touch_zones_ready or not (self.ui and self.ui.registerTouchZones) then return end
    self.ui:registerTouchZones({
        {
            id = "kopencil_quick_tap",
            ges = "tap",
            screen_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 },
            overrides = {
                "tap_forward",
                "tap_backward",
                "readerfooter_tap",
                "readerconfigmenu_tap",
                "readerhighlight_tap",
                "readermenu_tap",
                "paging_tap",
                "rolling_tap",
            },
            handler = function(ges)
                return self:onQuickZoneTap(ges)
            end,
        },
        {
            id = "kopencil_quick_hold",
            ges = "hold",
            screen_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 },
            overrides = { "readerhighlight_hold", "readerfooter_hold" },
            handler = function(ges)
                return self:onQuickZoneHold(ges)
            end,
        },
    })
    self._touch_zones_ready = true
end

function KOPencil:teardownPenInput()
    self._bridge:detach()
    self:resetHardwareToolStates()
end

function KOPencil:resetHardwareToolStates()
    self._bridge:resetButtons()
    self._live_session_role = nil
    self._erasing_deleted = nil
    self._marker:cancel()
    if self._eraser_ring_state then
        EraserRing.hide(self._eraser_ring_state, true)
    end
    self:cancelStraightenTimer()
    self:cancelHoldPickerTimer()
end

function KOPencil:onKeyPress(_, key)
    if not key then return false end
    local kstr = tostring(key.key or key)
    return self._bridge:onHardwareKeyPress(kstr)
end

function KOPencil:onKeyRelease(_, key)
    if not key then return false end
    local kstr = tostring(key.key or key)
    return self._bridge:onHardwareKeyRelease(kstr)
end

function KOPencil:onHardwareModifierReleased()
    if self._live_session_role == "highlight" and self._marker.active then
        self._marker:commit()
        self._live_session_role = nil
    elseif self._live_session_role == "eraser" then
        self:endEraseSession()
    end
end

-- ============================================================================
-- Overlay Detection & Page Helpers
-- ============================================================================

function KOPencil:getCurrentPage()
    if not self.ui then return 1 end
    if self.ui.paging then
        return (self.view and self.view.state and self.view.state.page)
            or self.ui.paging.current_page or 1
    end
    -- EPUB / rolling mode: use the actual displayed page number (doc:getCurrentPage /
    -- rolling.current_page / view.state.page) BEFORE getXPointer! On blank chapter-break
    -- pages, CREngine's getXPointer() snaps to the next chapter's text node, which would
    -- falsely return page+1 and leak the next page's strokes onto the blank page.
    local doc = self.ui.document
    if doc and doc.getCurrentPage then
        local ok, p = pcall(doc.getCurrentPage, doc)
        if ok and type(p) == "number" and p > 0 then
            return p
        end
    end
    if self.ui.rolling and type(self.ui.rolling.current_page) == "number" and self.ui.rolling.current_page > 0 then
        return self.ui.rolling.current_page
    end
    if self.view and self.view.state and type(self.view.state.page) == "number" and self.view.state.page > 0 then
        return self.view.state.page
    end
    if doc and doc.getXPointer then
        local xp = doc:getXPointer()
        if xp and doc.getPageFromXPointer then
            return doc:getPageFromXPointer(xp)
        end
        if xp then return xp end
    end
    return 1
end

function KOPencil:getStrokeCurrentPage(stroke)
    if not stroke then return nil end
    if self.smart_epub_reflow and stroke.anchor and self.ui and (self.ui.rolling or self.ui.paging) then
        local pg = ReflowAnchor.getCurrentPage(self.ui, stroke)
        if pg then return pg end
    end
    return stroke.page
end

function KOPencil:isOverlayActive(x, y)
    local stack = UIManager._window_stack
    if not stack or #stack <= 1 then return false end
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    for i = #stack, 2, -1 do
        local w = stack[i] and stack[i].widget
        if w and not w.invisible then
            local d = w.dimen or (type(w[1]) == "table" and w[1].dimen) or nil
            -- Modal widgets or full-screen dialogs always capture stylus input everywhere.
            if w.modal or not (x and y and d and d.x and d.y and d.w and d.h) then
                return true
            end
            local covers_screen = (d.w >= sw * 0.85 and d.h >= sh * 0.85)
            if covers_screen then
                return true
            end
            -- Non-modal floating/docked widgets (toolbar strip, plugin badges, small toasts)
            -- only block stylus input inside their own bounding box.
            if x >= d.x and x <= d.x + d.w and y >= d.y and y <= d.y + d.h then
                return true
            end
        end
    end
    return false
end

function KOPencil:isStylusSessionActive()
    return self._live_session_role ~= nil or self._live_stroke ~= nil or self._marker.active or self._qt_stylus_active == true
end

function KOPencil:handleQuickTriggerStylus(is_down)
    if is_down then
        if self._qt_stylus_active then return true end
        self._qt_stylus_active = true
        self._qt_stylus_held = false
        if self._qt_hold_timer then
            UIManager:unschedule(self._qt_hold_timer)
        end
        self._qt_hold_timer = function()
            self._qt_hold_timer = nil
            if not self._qt_stylus_active then return end
            self._qt_stylus_held = true
            if self.current_tool == TOOL_PEN then
                self.pen_straight_line = not self.pen_straight_line
                self:saveSettings()
                self:refreshQuickTrigger()
            elseif self.current_tool == TOOL_HIGHLIGHTER then
                self.highlighter_straight_line = not self.highlighter_straight_line
                self:saveSettings()
                self:refreshQuickTrigger()
            elseif self.current_tool == TOOL_ERASER and Features.isEnabled("smart_eraser_modes") then
                self:setEraserMode((self.eraser_mode == "partial") and "stroke" or "partial")
                self:refreshQuickTrigger()
            end
        end
        UIManager:scheduleIn(0.45, self._qt_hold_timer)
        return true
    else
        if not self._qt_stylus_active then return false end
        self._qt_stylus_active = false
        if self._qt_hold_timer then
            UIManager:unschedule(self._qt_hold_timer)
            self._qt_hold_timer = nil
        end
        local was_held = self._qt_stylus_held
        self._qt_stylus_held = false
        if not was_held then
            UIManager:nextTick(function() self:showToolbarPanel() end)
        end
        return true
    end
end

-- ============================================================================
-- Tool / Color / Width / Pen Case Setters
-- ============================================================================

function KOPencil:setTool(tool)
    if tool == TOOL_PEN or tool == TOOL_HIGHLIGHTER or tool == TOOL_ACCENT or tool == TOOL_ERASER
            or (tool == TOOL_LASSO and Features.isEnabled("lasso_select")) then
        if self._lasso and tool ~= TOOL_LASSO then
            self._lasso:clear(true)
        end
        self.current_tool = tool
        self:resetHardwareToolStates()
        self:saveSettings()
        self:refreshQuickTrigger()
    end
end

function KOPencil:setEraserMode(mode)
    if mode == "stroke" or mode == "partial" then
        self.eraser_mode = mode
        self:saveSettings()
    end
end

function KOPencil:setLassoMode(mode)
    if mode == "freehand" or mode == "rect" then
        self.lasso_mode = mode
        self:saveSettings()
    end
end

function KOPencil:toggleDrawingsVisibility()
    if not Features.isEnabled("hide_drawings") then return end
    self.drawings_hidden = not self.drawings_hidden
    if self._lasso then self._lasso:clear(false) end
    if self.view and Screen and Screen.bb then
        self.view:paintTo(Screen.bb, 0, 0)
        if self._toolbar_widget and self._toolbar_widget.paintTo then
            self._toolbar_widget:paintTo(Screen.bb, 0, 0)
        end
        Screen:refreshUI(0, 0, Screen:getWidth(), Screen:getHeight())
    elseif self.view then
        UIManager:setDirty(self.view, "ui")
    end
end

function KOPencil:setPenColor(color, color_name)
    local target = (self.current_tool == TOOL_ERASER) and TOOL_PEN or self.current_tool
    local ts = self.tool_settings[target] or self.tool_settings[TOOL_PEN]
    ts.color = color
    ts.color_name = color_name
    ts.color_hex = (type(color_name) == "string" and color_name:sub(1, 1) == "#") and color_name or nil
    self.active_custom_pen_id = nil
    self:saveSettings()
    self:refreshQuickTrigger()
end

function KOPencil:setPenWidth(width, skip_save)
    local target = self.current_tool
    local ts = self.tool_settings[target] or self.tool_settings[TOOL_PEN]
    ts.width = width
    if not skip_save then
        self:saveSettings()
    end
end

function KOPencil:setPenStyle(style)
    self.current_pen_style = style or PenEngine.STYLE_FINELINER
    self.active_custom_pen_id = nil
    self:saveSettings()
end

function KOPencil:saveCustomColor(hex)
    if type(hex) ~= "string" then return end
    self.custom_colors = self.custom_colors or {}
    local up = string.upper(hex)
    for _, existing in ipairs(self.custom_colors) do
        if string.upper(existing) == up then return end
    end
    table.insert(self.custom_colors, 1, up)
    while #self.custom_colors > 5 do
        table.remove(self.custom_colors)
    end
    self:saveSettings()
end

function KOPencil:removeCustomColor(hex)
    if type(hex) ~= "string" or not self.custom_colors then return end
    local up = string.upper(hex)
    for i = #self.custom_colors, 1, -1 do
        if string.upper(self.custom_colors[i]) == up then
            table.remove(self.custom_colors, i)
        end
    end
    self:saveSettings()
end

function KOPencil:applyCustomPen(pen)
    if not pen then return end
    local tool = pen.tool or TOOL_PEN
    self.current_tool = tool
    if tool == TOOL_PEN and pen.style then
        self.current_pen_style = pen.style
    end
    local ts = self.tool_settings[tool] or self.tool_settings[TOOL_PEN]
    if pen.width then ts.width = pen.width end
    if pen.color_hex then
        local col = PenEngine.hexToColor(pen.color_hex)
        if col then
            ts.color = col
            ts.color_name = pen.color_hex
            ts.color_hex = pen.color_hex
        end
    end
    self.active_custom_pen_id = pen.id
    self:saveSettings()
    self:refreshQuickTrigger()
end

function KOPencil:setInputDebugMode(enabled)
    self.input_debug_mode = (enabled == true)
    self:saveSettings()
end

function KOPencil:getReflowReportPath()
    return DataStorage:getDataDir() .. "/kopencil_reflow_report.txt"
end

function KOPencil:setReflowDebugReport(enabled)
    self.reflow_debug_report = (enabled == true)
    ReflowAnchor.setDebug(self.reflow_debug_report, self:getReflowReportPath())
    for _, s in ipairs(self.strokes or {}) do
        s._reflow_key = nil
        s._reflow_resolved = nil
    end
    self:saveSettings()
    if self.view then UIManager:setDirty(self.view, "ui") end
end

-- ============================================================================
-- Stylus Input Dispatcher (Draw / Erase / Native Highlight)
-- ============================================================================

function KOPencil:processStylusSample(is_down, x, y, role, pressure)
    if is_down then
        if not self._live_session_role then
            self:cancelDelayedRefresh()
            self:cancelDeferredSave()
            local eff_role = role
            if eff_role == "nib" then
                if self.current_tool == TOOL_ERASER then
                    eff_role = "eraser"
                elseif self.current_tool == TOOL_LASSO and Features.isEnabled("lasso_select") then
                    eff_role = "lasso"
                elseif self.current_tool == TOOL_ACCENT and self.experimental_text_highlight then
                    eff_role = "highlight"
                end
            elseif eff_role == "highlight" and not self.experimental_text_highlight then
                eff_role = "nib_accent"
            end

            -- Auto-unhide drawings if user starts drawing/erasing while hidden
            if self.drawings_hidden and (eff_role ~= "highlight") then
                self.drawings_hidden = false
                if self.view then UIManager:setDirty(self.view, "ui") end
            end

            self._live_session_role = eff_role
            self._last_pen_x = x
            self._last_pen_y = y

            if eff_role == "eraser" then
                self._erasing_deleted = {}
                self._erasing_replaced_old = {}
                self._erasing_replaced_new = {}
                self._erasing_created_set = {}
                self._erase_dirty_bounds = nil
                self._erase_prev_x = x
                self._erase_prev_y = y
                self:eraseAtPoint(x, y, true)
            elseif eff_role == "lasso" then
                self._lasso:begin(x, y)
            elseif eff_role == "highlight" then
                self._marker:begin(x, y)
            else
                local stroke_tool = (eff_role == "nib_accent") and TOOL_ACCENT or self.current_tool
                self:beginLiveStroke(stroke_tool, x, y, pressure)
                if self.experimental_color_picker then
                    self:armHoldPicker(x, y)
                end
            end
        else
            if self._live_session_role == "hold_picker_wait_up" then
                return true
            end
            if x ~= self._last_pen_x or y ~= self._last_pen_y then
                local r = self._live_session_role
                if r == "eraser" then
                    self:eraseAtPoint(x, y, false)
                elseif r == "lasso" then
                    self._lasso:move(x, y)
                elseif r == "highlight" then
                    self._marker:extend(x, y)
                else
                    self:trackHoldPickerMotion(x, y)
                    self:appendLivePoint(x, y, pressure)
                end
                self._last_pen_x = x
                self._last_pen_y = y
            end
        end
    else
        local r = self._live_session_role
        if r == "hold_picker_wait_up" then
            self._live_session_role = nil
            return true
        elseif r == "eraser" then
            self:endEraseSession()
        elseif r == "lasso" then
            self._live_session_role = nil
            self._lasso:finish()
        elseif r == "highlight" then
            self._marker:commit()
            self._live_session_role = nil
        elseif r ~= nil then
            self:cancelHoldPickerTimer()
            self:finishLiveStroke(false)
            self._live_session_role = nil
        end
    end
    return true
end

-- ============================================================================
-- Live Drawing Pipeline + Shape Recognition + Auto-Straightening
-- ============================================================================

function KOPencil:resolveStrokeColor(color, color_name)
    if self.night_mode_true_colors then
        return Wash.resolveColor(color, color_name, Screen.night_mode)
    end
    return color or Blitbuffer.COLOR_BLACK
end

function KOPencil:beginLiveStroke(tool, x, y, pressure)
    local ts = self.tool_settings[tool] or self.tool_settings[TOOL_PEN]
    local draw_col = self:resolveStrokeColor(ts.color, ts.color_name)
    local is_hl = (tool == TOOL_HIGHLIGHTER or tool == TOOL_ACCENT)

    self:cancelDelayedRefresh()
    self:cancelStraightenTimer()
    self._straighten_snapped = false
    self._live_wash = nil
    if is_hl and self.clean_highlighter_wash then
        local hl_w = max(12, (ts.width or 3) * 3)
        self._live_wash = Wash.beginLive(Screen:getWidth(), Screen:getHeight(), draw_col, hl_w)
    end

    self._live_stroke = {
        page           = self:getCurrentPage(),
        tool           = tool,
        pen_style      = (tool == TOOL_PEN) and (self.current_pen_style or PenEngine.STYLE_FINELINER) or nil,
        points         = {},
        width          = ts.width or 3,
        color          = ts.color,
        draw_color     = draw_col,
        draw_chromatic = PenEngine.isChromatic(draw_col),
        color_name     = ts.color_name,
        color_hex      = ts.color_hex,
        alpha          = ts.alpha or 1.0,
        datetime       = os.time(),
    }
    self._live_dirty = nil
    self._last_refresh_ts = time.now()
    self:appendLivePoint(x, y, pressure)
end

function KOPencil:drawMarkerSegmentFallback(bb, x1, y1, x2, y2, width, tint)
    local half = floor(width * 0.5)
    local dx, dy = x2 - x1, y2 - y1
    local steps = max(1, ceil(sqrt(dx * dx + dy * dy) / max(1, floor(half * 0.6))))
    for i = 0, steps do
        local u = i / steps
        bb:multiplyRectRGB(floor(x1 + dx * u) - half, floor(y1 + dy * u) - half, width, width, tint)
    end
end

function KOPencil:appendLivePoint(x, y, pressure)
    local st = self._live_stroke
    if not st or self._straighten_snapped then return end

    local pts = st.points
    local n_prev = #pts
    if n_prev >= 1 and Geo.manhattan(pts[n_prev].x, pts[n_prev].y, x, y) < 2 then
        return
    end
    local n = n_prev + 1
    local use_pressure = Features.isEnabled("pressure_sensitivity") and self.pressure_sensitivity
        and st.tool == TOOL_PEN and type(pressure) == "number" and pressure > 0
    pts[n] = use_pressure and { x = x, y = y, p = pressure } or { x = x, y = y }

    local is_hl = (st.tool == TOOL_HIGHLIGHTER or st.tool == TOOL_ACCENT)
    local p_mult = use_pressure and PenEngine.pressureScale(pressure) or 1.0
    local w = is_hl and max(12, (st.width or 3) * 3) or (st.width or 3)
    local col = st.draw_color
    local pad = floor(w * max(1.0, p_mult) * 0.5) + 3
    local dx0, dy0, dx1, dy1

    if n == 1 then
        if is_hl then
            if self._live_wash then
                Wash.addLivePoint(self._live_wash, Screen.bb, x, y)
            else
                local half = floor(w * 0.5)
                Screen.bb:multiplyRectRGB(x - half, y - half, w, w, Wash.toHighlighterTint(col))
            end
        else
            PenEngine.drawSegment(Screen.bb, x, y, x, y, w, col, st.pen_style, p_mult, st.draw_chromatic)
        end
        dx0, dy0, dx1, dy1 = x - pad, y - pad, x + pad, y + pad
    else
        local prev = pts[n - 1]
        if is_hl then
            if self._live_wash then
                Wash.addLiveSegment(self._live_wash, Screen.bb, prev.x, prev.y, x, y)
            else
                self:drawMarkerSegmentFallback(Screen.bb, prev.x, prev.y, x, y, w, Wash.toHighlighterTint(col))
            end
        else
            PenEngine.drawSegment(Screen.bb, prev.x, prev.y, x, y, w, col, st.pen_style, p_mult, st.draw_chromatic)
        end
        dx0 = min(prev.x, x) - pad
        dy0 = min(prev.y, y) - pad
        dx1 = max(prev.x, x) + pad
        dy1 = max(prev.y, y) + pad
    end

    if self._live_dirty then
        if dx0 < self._live_dirty.x0 then self._live_dirty.x0 = dx0 end
        if dy0 < self._live_dirty.y0 then self._live_dirty.y0 = dy0 end
        if dx1 > self._live_dirty.x1 then self._live_dirty.x1 = dx1 end
        if dy1 > self._live_dirty.y1 then self._live_dirty.y1 = dy1 end
    else
        self._live_dirty = { x0 = dx0, y0 = dy0, x1 = dx1, y1 = dy1 }
    end

    local now = time.now()
    local interval = is_hl and 65 or 16
    if time.to_ms(now - self._last_refresh_ts) >= interval and self._live_dirty then
        self._last_refresh_ts = now
        local rect = Geo.clampRect(self._live_dirty.x0, self._live_dirty.y0, self._live_dirty.x1, self._live_dirty.y1, 0, Screen:getWidth(), Screen:getHeight())
        if rect then
            if is_hl then
                Screen:refreshUI(rect.x, rect.y, rect.w, rect.h)
            else
                Screen:refreshFast(rect.x, rect.y, rect.w, rect.h)
            end
        end
        self._live_dirty = nil
    end

    -- Arm hold-to-straighten once stroke has enough points
    if self.hold_to_straighten and not self._straighten_snapped and n >= 4 then
        if not self._straighten_anchor_x or abs(x - self._straighten_anchor_x) > 8 or abs(y - self._straighten_anchor_y) > 8 then
            self._straighten_anchor_x = x
            self._straighten_anchor_y = y
            self._straighten_move_ts = now
            if not self._straighten_timer then
                self:armStraightenCheck(0.40)
            end
        end
    end
end

function KOPencil:applyAutoStraighten(st)
    if not (st and st.points and #st.points >= 2) then return false, nil end
    local should_snap = (st.tool == TOOL_PEN and self.pen_straight_line)
        or ((st.tool == TOOL_HIGHLIGHTER or st.tool == TOOL_ACCENT) and self.highlighter_straight_line)
    if not should_snap then return false, nil end

    local pts = st.points
    local b = Geo.computeBounds(pts)
    if not b then return false, nil end
    local bw, bh = b.x1 - b.x0, b.y1 - b.y0
    if bw < 14 and bh < 14 then return false, nil end

    local p0, p1 = pts[1], pts[#pts]
    local end_dist = sqrt((p1.x - p0.x) ^ 2 + (p1.y - p0.y) ^ 2)
    local diag = sqrt(bw * bw + bh * bh)

    -- Closed loop in straight-line pen mode becomes a neat rounded pill/capsule!
    if st.tool == TOOL_PEN and diag >= 28 and end_dist <= diag * 0.35 and bh >= 14 and bw >= 14 then
        local r = min(bw, bh) * 0.5
        local cx_l, cx_r = b.x0 + r, b.x1 - r
        local cy = (b.y0 + b.y1) * 0.5
        local out = {}
        local segs = 12
        for i = 0, segs do
            local a = -pi * 0.5 + (i / segs) * pi
            out[#out + 1] = { x = floor(cx_r + cos(a) * r + 0.5), y = floor(cy + sin(a) * r + 0.5) }
        end
        for i = 0, segs do
            local a = pi * 0.5 + (i / segs) * pi
            out[#out + 1] = { x = floor(cx_l + cos(a) * r + 0.5), y = floor(cy + sin(a) * r + 0.5) }
        end
        out[#out + 1] = { x = out[1].x, y = out[1].y }
        st.points = out
    else
        -- Snap nearly horizontal/vertical lines cleanly
        local x1, y1, x2, y2 = p0.x, p0.y, p1.x, p1.y
        if abs(y2 - y1) <= abs(x2 - x1) * 0.14 then
            local ym = floor((y1 + y2) * 0.5 + 0.5)
            y1, y2 = ym, ym
        elseif abs(x2 - x1) <= abs(y2 - y1) * 0.14 then
            local xm = floor((x1 + x2) * 0.5 + 0.5)
            x1, x2 = xm, xm
        end
        st.points = { { x = x1, y = y1 }, { x = x2, y = y2 } }
    end

    local pad = max(18, (st.width or 3) * 3)
    local rect = Geo.clampRect(b.x0, b.y0, b.x1, b.y1, pad, Screen:getWidth(), Screen:getHeight())
    return true, rect
end

function KOPencil:finishLiveStroke(silent_cancel)
    self:cancelStraightenTimer()
    local was_snapped = self._straighten_snapped
    self._straighten_snapped = false
    if self._live_wash then
        self._live_wash = Wash.endLive(self._live_wash)
    end

    local st = self._live_stroke
    local tail_dirty = self._live_dirty
    self._live_stroke = nil
    self._live_dirty = nil
    if not st or silent_cancel or not st.points or #st.points == 0 then
        return
    end

    -- Scribble-to-Erase: rapid zigzag over existing strokes deletes them instead of saving ink
    if Features.isEnabled("scribble_erase") and self.scribble_erase_enabled
            and not was_snapped and st.tool == TOOL_PEN and Recognize.isScribble(st.points) then
        if self:tryScribbleErase(st.points) then
            return
        end
    end

    local auto_snapped, snap_rect = false, nil
    if not was_snapped then
        auto_snapped, snap_rect = self:applyAutoStraighten(st)
    end

    -- #1 RED LINE: Capture smart EPUB / PDF reflow word anchor for proportional tracking!
    if self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging) then
        local prev_s = self.strokes and self.strokes[#self.strokes] or nil
        st.anchor = ReflowAnchor.capture(self.ui, st, prev_s)
    end

    local idx = self._store:append(st)
    self._groups:assignStroke(idx, st)
    self:scheduleDeferredSave()

    local is_hl = (st.tool == TOOL_HIGHLIGHTER or st.tool == TOOL_ACCENT)
    local b = Geo.computeBounds(st.points)
    local pad = is_hl and max(16, (st.width or 3) * 3) or max(12, ceil((st.width or 3) * 1.5) + 6)
    local bbox = b and Geo.clampRect(b.x0, b.y0, b.x1, b.y1, pad, Screen:getWidth(), Screen:getHeight()) or nil

    if auto_snapped and snap_rect and self.view and Screen and Screen.bb then
        self.view:paintTo(Screen.bb, 0, 0)
        Screen:refreshUI(snap_rect.x, snap_rect.y, snap_rect.w, snap_rect.h)
    elseif is_hl and bbox then
        Screen:refreshUI(bbox.x, bbox.y, bbox.w, bbox.h)
    else
        -- Flush any remaining live tail immediately in fast mode so stroke tips never lag
        if tail_dirty then
            local tail_rect = Geo.clampRect(tail_dirty.x0, tail_dirty.y0, tail_dirty.x1, tail_dirty.y1, 0, Screen:getWidth(), Screen:getHeight())
            if tail_rect then
                Screen:refreshFast(tail_rect.x, tail_rect.y, tail_rect.w, tail_rect.h)
            end
        end
        -- For chromatic ink on color e-ink (Kaleido 3), snap the whole finished word to true RGB
        -- once after the pen lifts and pauses (cancelled immediately if another stroke begins).
        if st.draw_chromatic and b then
            local padded = { x0 = b.x0 - pad, y0 = b.y0 - pad, x1 = b.x1 + pad, y1 = b.y1 + pad }
            self._pending_color_bounds = Geo.mergeBounds(self._pending_color_bounds, padded)
            self:scheduleColorFlush()
        end
    end
end

function KOPencil:cancelStraightenTimer()
    if self._straighten_timer then
        UIManager:unschedule(self._straighten_timer)
        self._straighten_timer = nil
    end
    self._straighten_anchor_x = nil
    self._straighten_anchor_y = nil
    self._straighten_move_ts = nil
end

function KOPencil:armStraightenCheck(delay)
    self:cancelStraightenTimer()
    self._straighten_timer = function()
        self._straighten_timer = nil
        local st = self._live_stroke
        if not (st and not self._straighten_snapped) then return end
        if self._straighten_move_ts then
            local elapsed = time.to_ms(time.now() - self._straighten_move_ts)
            if elapsed < 370 then
                self:armStraightenCheck(max(0.05, (400 - elapsed) / 1000))
                return
            end
        end
        local old_b = Geo.computeBounds(st.points)
        local new_pts = Recognize.detect(st.points)
        if new_pts and #new_pts >= 2 then
            self._straighten_snapped = true
            st.points = new_pts
            local new_b = Geo.computeBounds(new_pts)
            local merged = Geo.mergeBounds(old_b, new_b)
            local pad = max(18, (st.width or 3) * 3)
            local rect = merged and Geo.clampRect(merged.x0, merged.y0, merged.x1, merged.y1, pad, Screen:getWidth(), Screen:getHeight())
            if self.view and Screen and Screen.bb then
                self.view:paintTo(Screen.bb, 0, 0)
                if rect then
                    Screen:refreshUI(rect.x, rect.y, rect.w, rect.h)
                else
                    UIManager:setDirty(self.view, "ui")
                end
            end
        end
    end
    UIManager:scheduleIn(delay or 0.40, self._straighten_timer)
end

-- ============================================================================
-- Hold-Pen-Still Toolbar Trigger
-- ============================================================================

function KOPencil:cancelHoldPickerTimer()
    if self._hold_picker_timer then
        UIManager:unschedule(self._hold_picker_timer)
        self._hold_picker_timer = nil
    end
    self._hold_origin_x = nil
    self._hold_origin_y = nil
    self._hold_travel = 0
end

function KOPencil:armHoldPicker(x, y)
    self:cancelHoldPickerTimer()
    self._hold_origin_x = x
    self._hold_origin_y = y
    self._hold_travel = 0
    self._hold_picker_timer = function()
        self._hold_picker_timer = nil
        if not self._live_stroke then return end
        -- Cancel tiny initial dot and keep dominating stylus until pen lifts so pen-up
        -- NEVER leaks a stray tap that immediately closes the newly opened PopupPanel!
        self:finishLiveStroke(true)
        self._live_session_role = "hold_picker_wait_up"
        if self.view and Screen and Screen.bb then
            self.view:paintTo(Screen.bb, 0, 0)
        end
        self:showToolbarPanel()
    end
    UIManager:scheduleIn(0.65, self._hold_picker_timer)
end

function KOPencil:trackHoldPickerMotion(x, y)
    if not self._hold_origin_x then return end
    local tol = max(16, Screen:scaleBySize(18))
    self._hold_travel = (self._hold_travel or 0) + Geo.manhattan(self._last_pen_x, self._last_pen_y, x, y)
    if abs(x - self._hold_origin_x) > tol or abs(y - self._hold_origin_y) > tol or self._hold_travel > tol then
        self:cancelHoldPickerTimer()
    end
end

function KOPencil:tryScribbleErase(scribble_pts)
    local sb = Geo.computeBounds(scribble_pts)
    if not sb then return false end
    local page = self:getCurrentPage()
    local use_reflow = (self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging))
    local layout_key = use_reflow and ReflowAnchor.getLayoutKey(self.ui) or nil
    local view_key = use_reflow and ReflowAnchor.getViewKey(self.ui, page, layout_key) or nil

    local hit_indices = {}
    local dirty = { x0 = sb.x0, y0 = sb.y0, x1 = sb.x1, y1 = sb.y1 }
    for idx = 1, #self.strokes do
        local st = self.strokes[idx]
        if st then
            local pts = nil
            if use_reflow and st.anchor then
                if ReflowAnchor.isStrokeOnPage(self.ui, st, page, layout_key) then
                    local res = ReflowAnchor.resolveStroke(self.ui, st, page, view_key, layout_key, true)
                    if res then pts = res.points end
                end
            elseif st.page == page then
                pts = st.points
            end
            if pts and #pts > 0 then
                local b = Geo.computeBounds(pts)
                if b and Geo.boundsNear(sb, b, 10) then
                    -- Require genuine direct polyline intersection (>= 2 scribble points within 14px)
                    -- so cursive handwriting next to existing letters never accidentally erases them.
                    local touches = 0
                    local step = max(1, floor(#scribble_pts / 24))
                    for si = 1, #scribble_pts, step do
                        if Geo.hitsPolyline(scribble_pts[si].x, scribble_pts[si].y, pts, 14) then
                            touches = touches + 1
                            if touches >= 2 then break end
                        end
                    end
                    if touches >= 2 then
                        hit_indices[#hit_indices + 1] = idx
                        dirty = Geo.mergeBounds(dirty, b)
                    end
                end
            end
        end
    end
    if #hit_indices == 0 then return false end

    local removed = {}
    for i = #hit_indices, 1, -1 do
        removed[#removed + 1] = table.remove(self.strokes, hit_indices[i])
    end
    self._store:rebuildIndex()
    self._store:recordDeletion(removed)
    self._groups:rebuildFromStrokes(self.strokes)
    self:scheduleDeferredSave()

    local rect = Geo.clampRect(dirty.x0, dirty.y0, dirty.x1, dirty.y1, 20, Screen:getWidth(), Screen:getHeight())
    if self.view and Screen and Screen.bb then
        self.view:paintTo(Screen.bb, 0, 0)
        if rect then
            Screen:refreshUI(rect.x, rect.y, rect.w, rect.h)
        else
            UIManager:setDirty(self.view, "ui")
        end
    end
    return true
end

-- ============================================================================
-- Eraser & Undo / Redo
-- ============================================================================

function KOPencil:eraseAtPoint(x, y, first_touch)
    local page = self:getCurrentPage()
    -- Match the exact on-screen EraserRing radius so what the user touches inside the ring is erased 1:1!
    local radius = max(10, floor(self.tool_settings[TOOL_ERASER].width or 20))
    local emode = Features.isEnabled("smart_eraser_modes") and (self.eraser_mode or "stroke") or "stroke"
    local px = first_touch and x or (self._erase_prev_x or x)
    local py = first_touch and y or (self._erase_prev_y or y)
    self._erase_prev_x = x
    self._erase_prev_y = y

    local use_reflow = (self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging))
    local layout_key = use_reflow and ReflowAnchor.getLayoutKey(self.ui) or nil
    local view_key = use_reflow and ReflowAnchor.getViewKey(self.ui, page, layout_key) or nil

    local seg_b = {
        x0 = min(px, x), y0 = min(py, y),
        x1 = max(px, x), y1 = max(py, y),
    }

    local hit_indices = {}
    local hit_pts_map = {}
    local hit_other_segs = {}
    local dirty_bounds = nil

    for idx = 1, #self.strokes do
        local st = self.strokes[idx]
        if st then
            local pts_to_test = nil
            if use_reflow and st.anchor then
                if ReflowAnchor.isStrokeOnPage(self.ui, st, page, layout_key) then
                    local res = ReflowAnchor.resolveStroke(self.ui, st, page, view_key, layout_key, true)
                    if res then
                        pts_to_test = res.points
                        if res.extra_segments then
                            local is_hl = (st.tool == TOOL_HIGHLIGHTER or st.tool == TOOL_ACCENT)
                            local seg_r = radius + (is_hl and max(10, (st.width or 7) * 1.5) or (res.width or 3))
                            for si, seg in ipairs(res.extra_segments) do
                                local sb = Geo.computeBounds(seg)
                                if sb and Geo.boundsNear(seg_b, sb, seg_r) and Geo.hitsPolyline(x, y, seg, seg_r) then
                                    hit_indices[#hit_indices + 1] = idx
                                    hit_pts_map[idx] = seg
                                    local others = {}
                                    for oi, oseg in ipairs(res.extra_segments) do
                                        if oi ~= si then others[#others + 1] = oseg end
                                    end
                                    if #others > 0 then hit_other_segs[idx] = others end
                                    dirty_bounds = Geo.mergeBounds(dirty_bounds, sb)
                                    pts_to_test = nil
                                    break
                                end
                            end
                        end
                    end
                end
            elseif st.page == page then
                pts_to_test = st.points
            end

            if pts_to_test and #pts_to_test > 0 then
                local is_hl = (st.tool == TOOL_HIGHLIGHTER or st.tool == TOOL_ACCENT)
                local hit_r = radius + (is_hl and max(10, (st.width or 7) * 1.5) or (st.width or 3) * 0.5)
                local sb = Geo.computeBounds(pts_to_test)
                if sb and Geo.boundsNear(seg_b, sb, hit_r) then
                    local hit = Geo.hitsPolyline(x, y, pts_to_test, hit_r)
                        or (not first_touch and (
                            Geo.hitsPolyline(px, py, pts_to_test, hit_r)
                            or Geo.hitsPolyline(floor((px + x) * 0.5), floor((py + y) * 0.5), pts_to_test, hit_r)
                        ))
                    if hit then
                        hit_indices[#hit_indices + 1] = idx
                        hit_pts_map[idx] = pts_to_test
                        dirty_bounds = Geo.mergeBounds(dirty_bounds, sb)
                    end
                end
            end
        end
    end

    if #hit_indices > 0 then
        local removed = {}
        local created = {}
        for i = #hit_indices, 1, -1 do
            local ridx = hit_indices[i]
            local orig = table.remove(self.strokes, ridx)
            removed[#removed + 1] = orig
            local src_pts = hit_pts_map[ridx] or (orig and orig.points)
            if emode == "partial" and orig and src_pts and #src_pts >= 2 then
                -- Swept-segment cut: for wide highlighter bands, compensate for round brush half-width
                -- so the visible white gap matches the exact on-screen eraser ring diameter!
                local is_hl = (orig.tool == TOOL_HIGHLIGHTER or orig.tool == TOOL_ACCENT)
                local hl_half = is_hl and floor(max(12, (orig.width or 7) * 3) * 0.5) or 0
                local cut_r = is_hl and radius or max(10, radius + floor((orig.width or 3) * 0.5))
                local pieces = StrokeStore.splitPointsAtSegment(src_pts, px, py, x, y, cut_r, hl_half)
                local function addPiece(seg_pts)
                    local piece = {
                        page = orig.page, tool = orig.tool, pen_style = orig.pen_style,
                        points = seg_pts, width = orig.width, color = orig.color,
                        draw_color = orig.draw_color, draw_chromatic = orig.draw_chromatic,
                        color_name = orig.color_name, color_hex = orig.color_hex,
                        alpha = orig.alpha, datetime = orig.datetime,
                        _needs_reanchor = true,
                        _erased_split = true,
                    }
                    self.strokes[#self.strokes + 1] = piece
                    created[#created + 1] = piece
                end
                for _, seg_pts in ipairs(pieces) do
                    addPiece(seg_pts)
                end
                if hit_other_segs[ridx] then
                    for _, oseg in ipairs(hit_other_segs[ridx]) do
                        addPiece(oseg)
                    end
                end
            end
        end
        self._store:rebuildIndex()
        if emode == "partial" then
            self._erasing_replaced_old = self._erasing_replaced_old or {}
            self._erasing_replaced_new = self._erasing_replaced_new or {}
            self._erasing_created_set = self._erasing_created_set or {}
            for _, s in ipairs(removed) do
                if self._erasing_created_set[s] then
                    -- Intermediate piece created earlier in THIS same drag session:
                    -- drop it from new_strokes and NEVER add it to old_strokes (prevents
                    -- stacked duplicate highlighters turning orange/red/black on Undo!).
                    self._erasing_created_set[s] = nil
                    for k = #self._erasing_replaced_new, 1, -1 do
                        if self._erasing_replaced_new[k] == s then
                            table.remove(self._erasing_replaced_new, k)
                            break
                        end
                    end
                else
                    self._erasing_replaced_old[#self._erasing_replaced_old + 1] = s
                end
            end
            for _, s in ipairs(created) do
                self._erasing_created_set[s] = true
                self._erasing_replaced_new[#self._erasing_replaced_new + 1] = s
            end
        elseif self._erasing_deleted then
            for _, s in ipairs(removed) do
                self._erasing_deleted[#self._erasing_deleted + 1] = s
            end
        end
        local pad = max(24, radius * 2)
        if dirty_bounds then
            self._erase_dirty_bounds = Geo.mergeBounds(self._erase_dirty_bounds, {
                x0 = dirty_bounds.x0 - pad, y0 = dirty_bounds.y0 - pad,
                x1 = dirty_bounds.x1 + pad, y1 = dirty_bounds.y1 + pad,
            })
        end
        if emode == "partial" then
            -- Zero-lag freehand erasing: do NOT repaint the whole book/highlighters on every drag frame!
            -- Just move the live eraser ring; full clean repaint runs once when stylus lifts.
            if self.eraser_ring_enabled and self._eraser_ring_state then
                EraserRing.moveTo(self._eraser_ring_state, x, y, self.tool_settings[TOOL_ERASER].width, first_touch)
            end
        else
            if self._eraser_ring_state then
                EraserRing.discard(self._eraser_ring_state)
            end
            if self.view and Screen and Screen.bb then
                self.view:paintTo(Screen.bb, 0, 0)
                local rect = dirty_bounds and Geo.clampRect(dirty_bounds.x0, dirty_bounds.y0, dirty_bounds.x1, dirty_bounds.y1, pad, Screen:getWidth(), Screen:getHeight())
                if rect then
                    Screen:refreshFast(rect.x, rect.y, rect.w, rect.h)
                end
            end
            if self.eraser_ring_enabled and self._eraser_ring_state then
                EraserRing.moveTo(self._eraser_ring_state, x, y, self.tool_settings[TOOL_ERASER].width, true)
            end
        end
    else
        -- Also allow erasing native KOReader text highlights on first contact
        if first_touch and self.experimental_text_highlight then
            self._marker:eraseAtScreenPoint(x, y)
        end
        if self.eraser_ring_enabled and self._eraser_ring_state then
            EraserRing.moveTo(self._eraser_ring_state, x, y, self.tool_settings[TOOL_ERASER].width, first_touch)
        end
    end
    local rpad = max(28, (self.tool_settings[TOOL_ERASER].width or 20) + 12)
    self._erase_dirty_bounds = Geo.mergeBounds(self._erase_dirty_bounds, {
        x0 = min(px, x) - rpad, y0 = min(py, y) - rpad,
        x1 = max(px, x) + rpad, y1 = max(py, y) + rpad,
    })
end

function KOPencil:endEraseSession()
    self._live_session_role = nil
    self._last_erase_paint_ts = nil
    if self._eraser_ring_state then
        EraserRing.hide(self._eraser_ring_state, false)
    end
    -- Re-anchor surviving freehand-erased pieces ONCE on pen lift (fast & reflow-safe!)
    if self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging) then
        for _, st in ipairs(self.strokes or {}) do
            if st and st._needs_reanchor then
                st._needs_reanchor = nil
                st.anchor = ReflowAnchor.capture(self.ui, st, nil)
                st._reflow_key = nil
                st._reflow_resolved = nil
            end
        end
    end
    if self._erasing_replaced_old and (#self._erasing_replaced_old > 0 or (self._erasing_replaced_new and #self._erasing_replaced_new > 0)) then
        self._store:recordReplace(self._erasing_replaced_old, self._erasing_replaced_new)
        self._groups:rebuildFromStrokes(self.strokes)
        self:scheduleDeferredSave()
    elseif self._erasing_deleted and #self._erasing_deleted > 0 then
        self._store:recordDeletion(self._erasing_deleted)
        self._groups:rebuildFromStrokes(self.strokes)
        self:scheduleDeferredSave()
    end
    self._erasing_deleted = nil
    self._erasing_replaced_old = nil
    self._erasing_replaced_new = nil
    self._erasing_created_set = nil
    -- Repaint & crisp regional UI refresh ONLY on the erased/ring area
    local eb = self._erase_dirty_bounds
    self._erase_dirty_bounds = nil
    if self.view and Screen and Screen.bb then
        self.view:paintTo(Screen.bb, 0, 0)
    end
    local rect = eb and Geo.clampRect(eb.x0, eb.y0, eb.x1, eb.y1, 4, Screen:getWidth(), Screen:getHeight())
    if rect and Screen then
        Screen:refreshUI(rect.x, rect.y, rect.w, rect.h)
    elseif self.view then
        UIManager:setDirty(self.view, "ui")
    end
end

function KOPencil:undoLastStroke()
    if not self._store:popUndo() then return end
    self.undo_stack = self._store.history
    self.redo_stack = self._store.redo_history
    self._groups:rebuildFromStrokes(self.strokes)
    if self.view and Screen and Screen.bb then
        self.view:paintTo(Screen.bb, 0, 0)
        if self._toolbar_widget and self._toolbar_widget.paintTo then
            self._toolbar_widget:paintTo(Screen.bb, 0, 0)
        end
        Screen:refreshUI(0, 0, Screen:getWidth(), Screen:getHeight())
    else
        UIManager:setDirty("all", "ui")
    end
    self:scheduleDeferredSave()
end

function KOPencil:redoLastStroke()
    if not Features.isEnabled("redo") then return end
    if not self._store:popRedo() then return end
    self.undo_stack = self._store.history
    self.redo_stack = self._store.redo_history
    self._groups:rebuildFromStrokes(self.strokes)
    if self.view and Screen and Screen.bb then
        self.view:paintTo(Screen.bb, 0, 0)
        if self._toolbar_widget and self._toolbar_widget.paintTo then
            self._toolbar_widget:paintTo(Screen.bb, 0, 0)
        end
        Screen:refreshUI(0, 0, Screen:getWidth(), Screen:getHeight())
    else
        UIManager:setDirty("all", "ui")
    end
    self:scheduleDeferredSave()
end

-- Normalize confirmation keywords across ASCII, Turkish, German, and Russian uppercase forms.
local function normalizeConfirmKeyword(s)
    if type(s) ~= "string" then return "" end
    local trimmed = s:match("^%s*(.-)%s*$") or ""
    -- Map common non-ASCII uppercase letters to lowercase via UTF-8 byte escapes:
    -- Turkish dotted I (U+0130), dotless i (U+0131), German O-umlaut (U+00D6),
    -- Cyrillic U, D, A, L, I, T, soft-sign (U+0423..U+042C)
    trimmed = trimmed:gsub("\196\176", "i")
    trimmed = trimmed:gsub("\196\177", "i")
    trimmed = trimmed:gsub("\195\150", "\195\182")
    trimmed = trimmed:gsub("\208\163", "\209\131")
    trimmed = trimmed:gsub("\208\148", "\208\180")
    trimmed = trimmed:gsub("\208\144", "\208\176")
    trimmed = trimmed:gsub("\208\155", "\208\187")
    trimmed = trimmed:gsub("\208\152", "\208\184")
    trimmed = trimmed:gsub("\208\162", "\209\130")
    trimmed = trimmed:gsub("\208\172", "\209\140")
    -- Locale-independent ASCII A-Z lowercase so multi-byte UTF-8 sequences are never corrupted.
    return (trimmed:gsub("[A-Z]", function(c)
        return string.char(c:byte() + 32)
    end))
end

function KOPencil:hasCurrentPageStrokes()
    local page = self:getCurrentPage()
    local use_reflow = (self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging))
    local layout_key = use_reflow and ReflowAnchor.getLayoutKey(self.ui) or nil
    for i = 1, #self.strokes do
        local st = self.strokes[i]
        if st then
            if use_reflow and st.anchor then
                if ReflowAnchor.isStrokeOnPage(self.ui, st, page, layout_key) then
                    return true
                end
            elseif st.page == page then
                return true
            end
        end
    end
    return false
end

function KOPencil:confirmClearCurrentPageStrokes()
    if not self:hasCurrentPageStrokes() then
        UIManager:show(InfoMessage:new{
            text = _("No drawings on this page."),
            timeout = 1.5,
        })
        return
    end
    UIManager:show(ConfirmBox:new{
        text = _("Clear all drawings on this page?"),
        ok_text = _("Yes"),
        cancel_text = _("No"),
        ok_callback = function()
            self:clearCurrentPageStrokes()
        end,
    })
end

function KOPencil:confirmClearAllDocumentStrokes()
    if #self.strokes == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No drawings in this book."),
            timeout = 1.5,
        })
        return
    end
    local keyword = _("DELETE")
    local expected = normalizeConfirmKeyword(keyword)
    local dlg
    dlg = InputDialog:new{
        title = _("Clear all drawings in book"),
        description = string.format(
            _("This will permanently delete all drawings in this book.\nType \"%s\" to confirm:"),
            keyword
        ),
        input = "",
        input_hint = keyword,
        buttons = {
            {
                {
                    text = _("Cancel"),
                    callback = function()
                        UIManager:close(dlg)
                    end,
                },
                {
                    text = _("Delete"),
                    is_enter_default = true,
                    callback = function()
                        local entered = normalizeConfirmKeyword(dlg:getInputText())
                        if entered ~= "" and (entered == expected or entered == "delete") then
                            UIManager:close(dlg)
                            self:clearAllDocumentStrokes()
                            UIManager:show(InfoMessage:new{
                                text = _("All drawings in this book have been deleted."),
                                timeout = 1.8,
                            })
                        else
                            UIManager:show(InfoMessage:new{
                                text = string.format(_("Please type \"%s\" to confirm."), keyword),
                                timeout = 2,
                            })
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function KOPencil:clearCurrentPageStrokes()
    local page = self:getCurrentPage()
    local use_reflow = (self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging))
    local layout_key = use_reflow and ReflowAnchor.getLayoutKey(self.ui) or nil
    local removed = self._store:clearPage(page, function(st, pg)
        if use_reflow and st.anchor then
            return ReflowAnchor.isStrokeOnPage(self.ui, st, pg, layout_key)
        end
        return st.page == pg
    end)
    if removed > 0 then
        self._groups:rebuildFromStrokes(self.strokes)
        self:scheduleDeferredSave()
        if self.view then UIManager:setDirty(self.view, "ui") end
    end
end

function KOPencil:clearAllDocumentStrokes()
    if self._store:clearAll() > 0 then
        self._groups:setGroups({})
        self._store:save({})
        if self.view then UIManager:setDirty(self.view, "ui") end
    end
end

-- ============================================================================
-- Deferred Disk Save & Delayed Refresh
-- ============================================================================

function KOPencil:cancelDeferredSave()
    if self._delayed_save_fn then
        UIManager:unschedule(self._delayed_save_fn)
        self._delayed_save_fn = nil
    end
end

function KOPencil:scheduleDeferredSave()
    self:cancelDeferredSave()
    self._delayed_save_fn = function()
        self._delayed_save_fn = nil
        self._store:save(self._groups.groups)
    end
    -- Wait 3.5s after writing stops so disk I/O never slows down live handwriting
    UIManager:scheduleIn(3.5, self._delayed_save_fn)
end

function KOPencil:flushPendingSave()
    self:cancelDeferredSave()
    self._store:save(self._groups.groups)
    if self.experimental_bookmark_sync then
        self._groups:syncAllBookmarks()
    end
end

function KOPencil:cancelDelayedRefresh()
    if self._delayed_refresh_fn then
        UIManager:unschedule(self._delayed_refresh_fn)
        self._delayed_refresh_fn = nil
    end
end

function KOPencil:scheduleColorFlush()
    self:cancelDelayedRefresh()
    self._delayed_refresh_fn = function()
        self._delayed_refresh_fn = nil
        local cb = self._pending_color_bounds
        self._pending_color_bounds = nil
        local rect = cb and Geo.clampRect(cb.x0, cb.y0, cb.x1, cb.y1, 0, Screen:getWidth(), Screen:getHeight())
        if rect and Screen then
            Screen:refreshUI(rect.x, rect.y, rect.w, rect.h)
        end
    end
    UIManager:scheduleIn(0.50, self._delayed_refresh_fn)
end

function KOPencil:scheduleDelayedRefresh(mode)
    self:cancelDelayedRefresh()
    local m = mode or "fast"
    self._delayed_refresh_fn = function()
        self._delayed_refresh_fn = nil
        if self.view then
            UIManager:setDirty(self.view, m)
        end
    end
    UIManager:scheduleIn(0.6, self._delayed_refresh_fn)
end

-- ============================================================================
-- Stroke Rendering & View Module paintTo (EPUB Reflow Red-Line Preserved!)
-- ============================================================================

function KOPencil:renderStroke(bb, stroke)
    if not (bb and stroke and (stroke.points or stroke.extra_segments)) then return end
    local tool = stroke.tool or TOOL_PEN
    local ts = self.tool_settings[tool] or self.tool_settings[TOOL_PEN]
    local base_w = stroke.width or ts.width or 3
    local col = self:resolveStrokeColor(stroke.color or ts.color, stroke.color_name)
    local is_hl = (tool == TOOL_HIGHLIGHTER or tool == TOOL_ACCENT)
    local draw_w = is_hl and max(12, base_w * 3) or base_w

    local function drawList(pts)
        if not pts or #pts == 0 then return end
        if is_hl then
            if self.clean_highlighter_wash then
                Wash.renderHighlighterStroke(bb, pts, draw_w, col)
            else
                local tint = Wash.toHighlighterTint(col)
                if #pts == 1 then
                    local h = floor(draw_w * 0.5)
                    bb:multiplyRectRGB(pts[1].x - h, pts[1].y - h, draw_w, draw_w, tint)
                else
                    for i = 2, #pts do
                        self:drawMarkerSegmentFallback(bb, pts[i - 1].x, pts[i - 1].y, pts[i].x, pts[i].y, draw_w, tint)
                    end
                end
            end
        else
            PenEngine.renderPoints(bb, pts, draw_w, col, stroke.pen_style)
        end
    end

    if stroke.extra_segments then
        for _, seg in ipairs(stroke.extra_segments) do
            drawList(seg)
        end
    else
        drawList(stroke.points)
    end
end

function KOPencil:paintTo(bb, _x, _y)
    if self._capturing then return end
    if self.drawings_hidden then
        self:paintQuickTriggerIcon(bb)
        return
    end
    local page = self:getCurrentPage()
    local use_reflow = (self.smart_epub_reflow and self.ui and (self.ui.rolling or self.ui.paging))
    local layout_key = use_reflow and ReflowAnchor.getLayoutKey(self.ui) or nil
    local view_key = use_reflow and ReflowAnchor.getViewKey(self.ui, page, layout_key) or nil

    local rendered_reflow = {}
    local reflow_list = {}

    if use_reflow then
        for idx = 1, #self.strokes do
            local st = self.strokes[idx]
            if st and st.anchor and ReflowAnchor.isStrokeOnPage(self.ui, st, page, layout_key) then
                local resolved, status = ReflowAnchor.resolveStroke(self.ui, st, page, view_key, layout_key, true)
                if resolved and (status == "native" or status == "transformed") then
                    rendered_reflow[idx] = true
                    reflow_list[#reflow_list + 1] = resolved
                end
            end
        end
        if self.ui.rolling and #reflow_list >= 2 then
            pcall(ReflowAnchor.harmonize, reflow_list)
        end
        for i = 1, #reflow_list do
            self:renderStroke(bb, reflow_list[i])
        end
    end

    -- Strict page_strokes isolation: anchored strokes in reflow mode NEVER leak from old pages
    local page_list = self.page_strokes[page]
    if page_list then
        for i = 1, #page_list do
            local idx = page_list[i]
            local st = self.strokes[idx]
            if st then
                if use_reflow and st.anchor then
                    -- Rendered strictly via reflow_list above
                elseif not rendered_reflow[idx] then
                    self:renderStroke(bb, st)
                end
            end
        end
    end

    if self._live_stroke and self._live_stroke.page == page then
        self:renderStroke(bb, self._live_stroke)
    end

    if self._lasso and self._lasso:hasSelection() then
        self._lasso:paintTo(bb)
    end

    self:paintQuickTriggerIcon(bb)
end

-- ============================================================================
-- Corner Quick-Access Trigger Icon
-- ============================================================================

function KOPencil:getQuickTriggerRect()
    if not (self:isEnabled() and self.quick_trigger_enabled) then return nil end
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local sz = Screen:scaleBySize(34)
    local edge = 1
    local c = self.quick_trigger_corner or "bottom_right"
    local x = (c == "bottom_left" or c == "top_left") and edge or (sw - sz - edge)
    local y = (c == "top_left" or c == "top_right") and edge or (sh - sz - edge)
    return { x = x, y = y, w = sz, h = sz }
end

function KOPencil:isPointInQuickTrigger(x, y)
    local r = self:getQuickTriggerRect()
    if not (r and x and y) then return false end
    local pad = Screen:scaleBySize(10)
    return x >= r.x - pad and x <= r.x + r.w + pad
       and y >= r.y - pad and y <= r.y + r.h + pad
end

function KOPencil:refreshQuickTrigger()
    if not self:isEnabled() or not self.quick_trigger_enabled then
        self._quick_trigger_key = nil
        if self._quick_trigger_widget and self._quick_trigger_widget.free then
            self._quick_trigger_widget:free()
        end
        if self._quick_trigger_badge and self._quick_trigger_badge.free then
            self._quick_trigger_badge:free()
        end
        self._quick_trigger_widget = nil
        self._quick_trigger_badge = nil
        if self.view then UIManager:setDirty(self.view, "ui") end
        return
    end
    if self.toolbar_position and self.toolbar_position ~= "popup" then return end
    local r = self:getQuickTriggerRect()
    if r and Screen and Screen.bb then
        self:paintQuickTriggerIcon(Screen.bb)
        Screen:refreshUI(r.x, r.y, r.w, r.h)
    elseif self.view then
        UIManager:setDirty(self.view, "ui")
    end
end

function KOPencil:ensureQuickTriggerVisible()
    if not (self:isEnabled() and self.quick_trigger_enabled) then return end
    if self.toolbar_position and self.toolbar_position ~= "popup" then return end
    local r = self:getQuickTriggerRect()
    if r and Screen and Screen.bb then
        self:paintQuickTriggerIcon(Screen.bb)
        Screen:refreshUI(r.x, r.y, r.w, r.h)
    end
end

function KOPencil:paintQuickTriggerIcon(bb)
    if self._exporting_hide_ui then return end
    if not (self:isEnabled() and self.quick_trigger_enabled) then return end
    if self.toolbar_position and self.toolbar_position ~= "popup" then return end
    local r = self:getQuickTriggerRect()
    if not (r and bb) then return end
    local icon_map = {
        [TOOL_PEN]         = "pencil.svg",
        [TOOL_HIGHLIGHTER] = "marker.svg",
        [TOOL_ACCENT]      = "highlighter.svg",
        [TOOL_ERASER]      = "eraser.svg",
        [TOOL_LASSO]       = "lasso.svg",
    }
    local t = self.current_tool or TOOL_PEN
    local ts = self.tool_settings[t] or self.tool_settings[TOOL_PEN]
    local accent_col = (t ~= TOOL_ERASER and ts and ts.color) or Blitbuffer.Color8(0x2A)
    local ar, ag, ab = PenEngine.colorToRGB(accent_col)
    local alum = 0.299 * (ar or 0) + 0.587 * (ag or 0) + 0.114 * (ab or 0)
    local badge_fg = (alum > 165) and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE
    local badge_txt = nil
    if t == TOOL_PEN then
        badge_txt = self.pen_straight_line and "━" or "T"
    elseif t == TOOL_HIGHLIGHTER or t == TOOL_ACCENT then
        badge_txt = self.highlighter_straight_line and "━" or "/"
    elseif t == TOOL_ERASER and Features.isEnabled("smart_eraser_modes") then
        badge_txt = (self.eraser_mode == "partial") and "○" or "━"
    end
    local is_night = (Screen and Screen.night_mode) and 1 or 0
    local key = string.format("%s_%d_%d_%d_%s_%d_%d", t, ar or 0, ag or 0, ab or 0, tostring(badge_txt or ""), r.w, is_night)
    if self._quick_trigger_key ~= key or not self._quick_trigger_widget then
        self._quick_trigger_key = key
        local icon_sz = max(13, floor(r.w * 0.52))
        local base_icon = icon_map[t] or "pencil.svg"
        if is_night == 1 then
            local n_icon = base_icon:gsub("%.svg$", "_night.svg")
            local nf = io.open(PLUGIN_DIR .. "/icons/" .. n_icon, "r")
            if nf then nf:close(); base_icon = n_icon end
        end
        local icon_path = PLUGIN_DIR .. "/icons/" .. base_icon
        local inner = ImageWidget:new{ file = icon_path, width = icon_sz, height = icon_sz, scale_factor = 0, alpha = true, is_icon = true }
        self._quick_trigger_widget = FrameContainer:new{
            width = r.w, height = r.h,
            bordersize = 2,
            color = accent_col,
            background = Blitbuffer.COLOR_WHITE,
            radius = max(4, floor(r.w / 2) - 2),
            padding = 0, margin = 0,
            [1] = CenterContainer:new{ dimen = Geom:new{ w = r.w - 4, h = r.h - 4 }, [1] = inner },
        }
        if badge_txt then
            local bsz = max(12, floor(r.w * 0.42))
            self._quick_trigger_badge = FrameContainer:new{
                width = bsz, height = bsz,
                bordersize = 1,
                color = Blitbuffer.COLOR_DARK_GRAY,
                background = accent_col,
                radius = max(2, floor(bsz / 2) - 1),
                padding = 0, margin = 0,
                [1] = CenterContainer:new{
                    dimen = Geom:new{ w = bsz - 2, h = bsz - 2 },
                    [1] = TextWidget:new{ text = badge_txt, face = Font:getFace("infofont", 9), bold = true, fgcolor = badge_fg },
                },
            }
            self._quick_trigger_badge_sz = bsz
        else
            self._quick_trigger_badge = nil
            self._quick_trigger_badge_sz = 0
        end
    end
    self._quick_trigger_widget:paintTo(bb, r.x, r.y)
    if self._quick_trigger_badge then
        local bsz = self._quick_trigger_badge_sz or self._quick_trigger_badge.width
        self._quick_trigger_badge:paintTo(bb, r.x + r.w - bsz, r.y + r.h - bsz)
    end
end

function KOPencil:onQuickZoneTap(ges)
    if not (self:isEnabled() and ges and ges.pos) then return false end
    if self:isOverlayActive(ges.pos.x, ges.pos.y) then return false end
    if self:isPointInQuickTrigger(ges.pos.x, ges.pos.y) then
        self:showToolbarPanel()
        return true
    end
    if not self.smart_epub_reflow and self._groups:handleBadgeTap(ges.pos.x, ges.pos.y, self:getCurrentPage()) then
        return true
    end
    return false
end

function KOPencil:onQuickZoneHold(ges)
    if not (self:isEnabled() and ges and ges.pos) then return false end
    if self:isOverlayActive(ges.pos.x, ges.pos.y) then return false end
    if self:isPointInQuickTrigger(ges.pos.x, ges.pos.y) then
        if self.current_tool == TOOL_PEN then
            self.pen_straight_line = not self.pen_straight_line
            self:saveSettings()
            self:refreshQuickTrigger()
            return true
        elseif self.current_tool == TOOL_HIGHLIGHTER then
            self.highlighter_straight_line = not self.highlighter_straight_line
            self:saveSettings()
            self:refreshQuickTrigger()
            return true
        elseif self.current_tool == TOOL_ERASER and Features.isEnabled("smart_eraser_modes") then
            self:setEraserMode((self.eraser_mode == "partial") and "stroke" or "partial")
            self:refreshQuickTrigger()
            return true
        end
    end
    return false
end

-- ============================================================================
-- UI, Export, Bookmarks, Updater & Main Menu
-- ============================================================================

function KOPencil:showToolbarPanel()
    if self._toolbar_widget then
        UIManager:close(self._toolbar_widget)
        self._toolbar_widget = nil
    end
    self._toolbar_widget = ToolbarUI.show(self, PLUGIN_DIR, _)
end

function KOPencil:showSettingsDialog(initial_tab)
    SettingsUI.show(self, _, initial_tab)
end

function KOPencil:openKOReaderPencilMenu()
    local menu = self.ui and self.ui.menu
    if not menu then return end
    menu:onShowMenu()
    local main_menu = menu.menu_container and menu.menu_container[1]
    if main_menu and type(main_menu.onMenuSelect) == "function" then
        local items = {}
        self:addToMainMenu(items)
        if items.kopencil then
            main_menu:onMenuSelect(items.kopencil)
        end
    end
end

function KOPencil:checkForUpdates()
    Updater.check(self, PLUGIN_DIR, _, false)
end

function KOPencil:syncAllBookmarks()
    return self._groups:syncAllBookmarks()
end

function KOPencil:removeAllPencilBookmarks()
    return self._groups:removeAllBookmarks()
end

function KOPencil:exportCurrentPagePNG()
    return Storage.exportCurrentPagePNG(self.ui, self)
end

function KOPencil:exportAllAnnotatedPagesPNG()
    return Storage.exportAllAnnotatedPagesPNG(self.ui, self)
end

function KOPencil:exportCurrentPagePDF()
    return PdfExport.exportCurrentPagePDF(self.ui, self, _)
end

function KOPencil:exportRangePDF()
    return PdfExport.promptAndExportRangePDF(self.ui, self, _)
end

function KOPencil:exportAnnotatedPagesPDF()
    return PdfExport.exportAnnotatedPagesPDF(self.ui, self, _)
end

function KOPencil:showAnnotatedPages()
    if Features.isEnabled("annotated_pages_browser") then
        PageBrowser.show(self, _)
    end
end

function KOPencil:showColorLabels()
    if Features.isEnabled("color_labels") then
        ColorLabels.showManager(self, _)
    end
end

function KOPencil:exportWholeBookPDF()
    return PdfExport.exportWholeBookPDF(self.ui, self, _)
end

function KOPencil:addToMainMenu(menu_items)
    menu_items.kopencil = {
        text = "KOPencil",
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Enabled"),
                checked_func = function() return self:isEnabled() end,
                callback = function() self:setEnabled(not self:isEnabled()) end,
            },
            {
                text = _("Hide drawings temporarily"),
                enabled_func = function() return Features.isEnabled("hide_drawings") end,
                checked_func = function() return self.drawings_hidden == true end,
                ios_toggle = true,
                keep_menu_open = true,
                callback = function() self:toggleDrawingsVisibility() end,
            },
            {
                text = _("Annotated Pages"),
                enabled_func = function() return Features.isEnabled("annotated_pages_browser") end,
                callback = function()
                    UIManager:nextTick(function() self:showAnnotatedPages() end)
                end,
            },
            {
                text = _("Clear drawings on this page"),
                callback = function()
                    UIManager:nextTick(function() self:confirmClearCurrentPageStrokes() end)
                end,
            },
            {
                text = _("Clear all drawings in book"),
                callback = function()
                    UIManager:nextTick(function() self:confirmClearAllDocumentStrokes() end)
                end,
            },
            {
                text = _("Export"),
                sub_item_table = {
                    { text = _("Export current page (PNG)"), callback = function() self:exportCurrentPagePNG() end },
                    { text = _("Export all annotated pages (PNG)"), callback = function() self:exportAllAnnotatedPagesPNG() end },
                    { text = _("Export current page (PDF)"), callback = function() self:exportCurrentPagePDF() end },
                    { text = _("Export annotated pages only (PDF)"), callback = function() self:exportAnnotatedPagesPDF() end },
                    { text = _("Export whole book (PDF)"), callback = function() self:exportWholeBookPDF() end },
                },
            },
            {
                text = _("Clear preview cache"),
                callback = function()
                    self._groups:clearPreviewDir()
                    UIManager:show(InfoMessage:new{ text = _("Preview cache cleared."), timeout = 1.5 })
                end,
            },
            {
                text = _("Open Toolbar"),
                callback = function()
                    UIManager:nextTick(function() self:showToolbarPanel() end)
                end,
            },
            {
                text = _("Advanced Settings"),
                separator = true,
                callback = function()
                    UIManager:nextTick(function() self:showSettingsDialog() end)
                end,
            },
            {
                text = _("EPUB tracking report"),
                checked_func = function() return self.reflow_debug_report == true end,
                ios_toggle = true,
                keep_menu_open = true,
                callback = function()
                    self:setReflowDebugReport(not (self.reflow_debug_report == true))
                end,
            },
            {
                text = _("Stylus signal report"),
                checked_func = function() return self.input_debug_mode == true end,
                ios_toggle = true,
                keep_menu_open = true,
                separator = true,
                callback = function()
                    self:setInputDebugMode(not (self.input_debug_mode == true))
                end,
            },
            {
                text = _("Updates & About"),
                sub_item_table_func = function()
                    return {
                        {
                            text = _("Check for Updates"),
                            callback = function()
                                UIManager:nextTick(function() self:checkForUpdates(false) end)
                            end,
                        },
                        {
                            text = _("Automatic update check"),
                            checked_func = function() return self.auto_update_check == true end,
                            ios_toggle = true,
                            keep_menu_open = true,
                            callback = function()
                                self.auto_update_check = not (self.auto_update_check == true)
                                self:saveSettings()
                            end,
                        },
                        {
                            text = _("About"),
                            callback = function()
                                local ver = self:getVersion() or "1.02"
                                UIManager:show(InfoMessage:new{
                                    text = string.format(
                                        "KOPencil v%s\n%s: yanllsama\nGitHub: github.com/yanllsama/kopencil.koplugin\n\n%s",
                                        tostring(ver),
                                        _("Author"),
                                        _("Smart EPUB & PDF stylus annotation plugin for KOReader.")
                                    ),
                                })
                            end,
                        },
                    }
                end,
            },
        },
    }
end

return KOPencil
