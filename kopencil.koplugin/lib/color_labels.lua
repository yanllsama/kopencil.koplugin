--[[--
Custom Color Meaning Labels for KOPencil (kopencil.koplugin) — Author: yanllsama.

Allows assigning optional short category labels to each palette color
(e.g. Yellow = "Important", Pink = "Quote", Blue = "Research") so readers
can build a personal color-coding system for notes and highlights.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.color_labels
--]]--

local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")

local ColorLabels = {}

function ColorLabels.get(plugin, color_name)
    if not (plugin and type(plugin.color_labels) == "table" and color_name) then
        return nil
    end
    local v = plugin.color_labels[color_name]
    if type(v) == "string" and v ~= "" then
        return v
    end
    return nil
end

function ColorLabels.set(plugin, color_name, label)
    if not (plugin and color_name) then return end
    plugin.color_labels = plugin.color_labels or {}
    local trimmed = type(label) == "string" and label:match("^%s*(.-)%s*$") or ""
    if trimmed == "" then
        plugin.color_labels[color_name] = nil
    else
        plugin.color_labels[color_name] = trimmed
    end
    plugin:saveSettings()
end

function ColorLabels.editSingle(plugin, color_name, _, on_saved)
    local cur = ColorLabels.get(plugin, color_name) or ""
    local dlg
    dlg = InputDialog:new{
        title = string.format("%s — %s", _("Color Label"), _(color_name)),
        input = cur,
        input_hint = _("e.g. Important, Quote, Research"),
        buttons = {
            {
                {
                    text = _("Clear"),
                    callback = function()
                        UIManager:close(dlg)
                        ColorLabels.set(plugin, color_name, "")
                        if on_saved then on_saved() end
                    end,
                },
                {
                    text = _("Cancel"),
                    callback = function()
                        UIManager:close(dlg)
                    end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local val = dlg:getInputText()
                        UIManager:close(dlg)
                        ColorLabels.set(plugin, color_name, val)
                        if on_saved then on_saved() end
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function ColorLabels.showManager(plugin, _)
    local function buildItems()
        local items = {}
        for _, pc in ipairs(plugin.available_colors or {}) do
            local lbl = ColorLabels.get(plugin, pc.name)
            items[#items + 1] = {
                text = _(pc.name),
                mandatory = lbl or "—",
                color_name = pc.name,
            }
        end
        return items
    end

    local menu
    menu = Menu:new{
        title = _("Color Labels"),
        item_table = buildItems(),
        is_borderless = true,
        is_popout = false,
        onMenuSelect = function(_, item)
            if item and item.color_name then
                ColorLabels.editSingle(plugin, item.color_name, _, function()
                    menu:switchItemTable(nil, buildItems())
                end)
            end
        end,
    }
    UIManager:show(menu)
end

return ColorLabels
