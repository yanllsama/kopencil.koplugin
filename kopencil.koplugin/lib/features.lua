--[[--
Central Feature Flags for KOPencil (kopencil.koplugin) — Author: yanllsama.

Allows enabling or disabling individual feature modules cleanly across releases
without removing code or risking regressions. Toggle any flag to `false` to hide
that feature cleanly from UI menus, toolbars, and input pipelines.

LuaJIT / Lua 5.1 compatible.
@module kopencil.lib.features
--]]--

local Features = {
    -- 1. Scribble-to-Erase (zigzag over strokes to erase without switching tools)
    scribble_erase          = true,
    -- 2. Redo button alongside Undo
    redo                    = true,
    -- 3. Temporary Hide / Show all drawings (clean reading toggle)
    hide_drawings           = true,
    -- 4. Annotated Pages Browser (jump to / navigate pages with drawings)
    annotated_pages_browser = true,
    -- 5. Export ONLY Annotated Pages as a single summary PDF
    annotated_pdf_export    = true,
    -- 6. Arrow (->) and Margin Bracket (} / {) geometric shape recognition
    arrow_bracket_shapes    = true,
    -- 7. Lasso selection tool (select, move, recolor, delete strokes)
    lasso_select            = true,
    -- 8. Smart Eraser modes (whole stroke / partial segment / highlighter-only)
    smart_eraser_modes      = true,
    -- 9. Custom meaning labels for highlight & pen colors (deferred for later review)
    color_labels            = false,
    -- 10. Stylus pressure sensitivity for expressive pen width modulation
    pressure_sensitivity    = true,
}

function Features.isEnabled(key)
    return Features[key] == true
end

return Features
