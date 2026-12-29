--[[--
Annotated Pages Browser for KOPencil (kopencil.koplugin) — Author: yanllsama.

Collects all pages containing drawings in the current book (resolving current
EPUB reflow page numbers when active), displays a clean jump list with chapter
titles and stroke counts, and provides previous/next annotated page navigation.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.page_browser
--]]--

local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")

local PageBrowser = {}

--- Collect sorted list of { page = number, count = number, chapter = string }
function PageBrowser.collectPages(plugin)
    local counts = {}
    for _, st in ipairs(plugin.strokes or {}) do
        local pg = plugin:getStrokeCurrentPage(st)
        if type(pg) == "number" and pg >= 1 then
            counts[pg] = (counts[pg] or 0) + 1
        end
    end
    local pages = {}
    for pg, cnt in pairs(counts) do
        pages[#pages + 1] = { page = pg, count = cnt }
    end
    table.sort(pages, function(a, b) return a.page < b.page end)

    local toc = plugin.ui and plugin.ui.toc
    for _, entry in ipairs(pages) do
        local ch = ""
        if toc and toc.getTocTitleByPage then
            local ok, title = pcall(toc.getTocTitleByPage, toc, entry.page)
            if ok and type(title) == "string" and title ~= "" then
                ch = title
            end
        end
        entry.chapter = ch
    end
    return pages
end

function PageBrowser.jumpToPage(plugin, page)
    local ui = plugin and plugin.ui
    if not (ui and type(page) == "number") then return false end
    ui:handleEvent(Event:new("GotoPage", page))
    return true
end

function PageBrowser.jumpRelative(plugin, delta, _)
    local pages = PageBrowser.collectPages(plugin)
    if #pages == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No annotated pages in this book."),
            timeout = 2,
        })
        return false
    end
    local cur = plugin:getCurrentPage() or 1
    local target = nil
    if delta > 0 then
        for i = 1, #pages do
            if pages[i].page > cur then
                target = pages[i].page
                break
            end
        end
        target = target or pages[1].page
    else
        for i = #pages, 1, -1 do
            if pages[i].page < cur then
                target = pages[i].page
                break
            end
        end
        target = target or pages[#pages].page
    end
    return PageBrowser.jumpToPage(plugin, target)
end

function PageBrowser.show(plugin, _)
    local pages = PageBrowser.collectPages(plugin)
    if #pages == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No annotated pages in this book."),
            timeout = 2.5,
        })
        return
    end

    local cur_pg = plugin:getCurrentPage() or 1
    local item_table = {}
    for _i, entry in ipairs(pages) do
        local mark = (entry.page == cur_pg) and "• " or ""
        local label = entry.chapter ~= ""
            and string.format("%s%s %d — %s", mark, _("Page"), entry.page, entry.chapter)
            or string.format("%s%s %d", mark, _("Page"), entry.page)
        item_table[#item_table + 1] = {
            text = label,
            mandatory = string.format("%d %s", entry.count, _("strokes")),
            page = entry.page,
        }
    end

    local menu
    menu = Menu:new{
        title = string.format("%s (%d)", _("Annotated Pages"), #pages),
        item_table = item_table,
        is_borderless = true,
        is_popout = false,
        onMenuSelect = function(_, item)
            if item and item.page then
                UIManager:close(menu)
                PageBrowser.jumpToPage(plugin, item.page)
            end
        end,
    }
    UIManager:show(menu)
end

return PageBrowser
