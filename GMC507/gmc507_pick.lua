--[[
GMC 507 plugin-side click picking ("compatibility mode").

COPIED FROM G5/g5_pick.lua (carrier scripts, last edited 2026-11-13, the G-load
pick-drift fix), copied 2026-11-13. Keep the body in step with it so later fixes
port across. Differences from the G5 file, all marked "GMC507:" below:
  * one group for the whole unit (like gtx327_pick.lua): one window, one outline;
  * mouse wheel only acts over a pair (HDG / ALT ring, pitch wheel), not over a key;
  * windows are created once and kept across XLua Disable / Enable (xLua keeps
    every callback it is handed): disable() only hides them, destroy() (XPluginStop)
    removes them; load() is a no-op when it already ran for the same files;
  * multi-monitor check: ported 2026-11-13 from GTX327 gtx327_pick.lua (the 2026-11-13 version, lines
    ~360-404: shape check plus a count of the monitors X-Plane fills, asked once the desktop bounds
    have settled). Stricter than the GTX327 here: when X-Plane cannot say how many monitors it fills
    (no XPLMGetAllMonitorBoundsGlobal, or it errors), or the answer is still pending after a size
    change, 3D clicks stay OFF (logged once) rather than guessed ON. The popup and the bindings work.
Manipulators in GMC507.obj: knob2 (12 keys, 2 knob pushes) = held command;
switch_left_right (HDG / ALT rings, right command first); switch_up_down (pitch wheel).
Native semantics of ATTR_manip_command_switch_up_down (OBJ8 spec, developer.x-plane.com, "These
manipulators add a switch or knob manipulator ... one for increasing the switch position (e.g. switch
moves up) and one for decreasing"): the FIRST command is the upper half, the SECOND the lower half.
pair_index below does exactly that. The real unit prints DN on top and UP below, so the OBJ lists
wheel_dn first (gmc507_build_3d.py), the same as the popup (top = wheel_dn, bottom = wheel_up).
Mouse wheel (X-Plane's native rule, the same as Laminar's SR22 and SF50): scroll up = the pair's FIRST
command, for the rings and the pitch wheel alike. For the pitch wheel (DN listed first) scroll up = wheel_dn
= NOSE DN, scroll down = wheel_up (Eric, 2026-11-13); see on_wheel.

GMC507.obj is attached as an ordinary object so that any aircraft can take it
without giving up its own cockpit object. With Plane Maker's "clickable" box
ticked for that object (.acf _obj_flags bit 16384, X-Plane 12.4.4) X-Plane picks
its manipulators itself. Without it (or in an older X-Plane) only the ONE cockpit
object is picked, as the OBJ8 spec still says, and this module is the fallback that
emulates them:

  * GMC507.obj is read at start-up: every ATTR_manip_* batch (type, cursor,
    commands, triangles with the static part of their animation).
  * The .acf is read for the slot(s) that attach GMC507.obj: offset, rotation,
    hide dataref. Plugin picking switches itself off for a slot that X-Plane
    can already pick natively (the slot is "clickable", or IS the cockpit object,
    or the host cockpit object already carries the GMC 507 click regions), so
    nothing ever fires twice.
  * Every frame the manipulator groups (knob, power button) are projected with
    the 3D-cockpit camera; one small, invisible, undecorated window is laid
    tightly over each group (clipped to the screen; any size, so a zoomed-in
    view keeps its clicks). Nothing of the host aircraft outside those
    rectangles is ever covered.
  * Seen at an angle the unit is a slanted shape, and its upright rectangle
    reaches over its neighbours (a radio stacked below a transponder took
    its 0 and 1 keys, 2026-11-04). So every frame: with the mouse over the
    group's outline (convex hull of its click regions) the window comes to
    the front once; with the mouse inside the rectangle but off the outline
    the window steps aside, and the click goes to whatever is below (another
    window, or the host). Misses inside the outline stay swallowed. Same rule
    for every unit that uses this recipe; no click
    pass-through (the SDK warns it breaks mouse tracking).
  * Inside a window, the mouse ray is intersected with the manipulator
    triangles: a hit fires the command (Begin on mouse down, End on mouse up,
    like X-Plane's own manipulators) and sets the cursor. Mouse wheel turns
    the knob.

Limits: 3D cockpit view only (no VR controllers, no external views); host
geometry in front of the GMC 507 does not block it; only ANIM_trans offsets are
applied (rotations are ignored, fine for round knobs).
--]]

local P = {}

local U, log, config
local FT = 0.3048
local MIN_NATIVE_BUILD = 124400   -- X-Plane 12.4.4: the first version whose "clickable" box was seen working

local slots = {}        -- attached GMC507.obj instances: base offset (m, CG frame), rotation, hide dataref
local groups = {}       -- manipulator groups: { batches = {...}, corners = {...}, win = window }
local active = nil      -- { cmd = ref } command held by the current click
local dr = {}
local enabled = false
local loaded = nil          -- GMC507: obj_path .. "|" .. acf_path of the last successful load
local status = "off"

-----------------------------------------------------------------------------
-- small vector helpers (tables {x, y, z})
-----------------------------------------------------------------------------

local sin, cos, rad, tan = math.sin, math.cos, math.rad, math.tan

local function rot_x(v, a) local c, s = cos(a), sin(a); return { v[1], v[2] * c - v[3] * s, v[2] * s + v[3] * c } end
local function rot_y(v, a) local c, s = cos(a), sin(a); return { v[1] * c + v[3] * s, v[2], -v[1] * s + v[3] * c } end
local function rot_z(v, a) local c, s = cos(a), sin(a); return { v[1] * c - v[2] * s, v[1] * s + v[2] * c, v[3] } end

-- X-Plane heading/pitch/roll (deg) -> rotation of a vector from the rotated
-- frame into the parent frame; inverse undoes it. Same convention for the
-- pilot's head and for attached objects (heading CW, pitch up, roll right).
local function to_parent(v, psi, the, phi) return rot_y(rot_x(rot_z(v, -rad(phi)), rad(the)), -rad(psi)) end
local function to_child(v, psi, the, phi) return rot_z(rot_x(rot_y(v, rad(psi)), -rad(the)), rad(phi)) end

local function sub(a, b) return { a[1] - b[1], a[2] - b[2], a[3] - b[3] } end
local function add(a, b) return { a[1] + b[1], a[2] + b[2], a[3] + b[3] } end
local function cross(a, b) return { a[2] * b[3] - a[3] * b[2], a[3] * b[1] - a[1] * b[3], a[1] * b[2] - a[2] * b[1] } end
local function dot(a, b) return a[1] * b[1] + a[2] * b[2] + a[3] * b[3] end

-- Moller-Trumbore, both faces; returns distance along the ray or nil
local function ray_tri(o, d, a, b, c)
    local e1, e2 = sub(b, a), sub(c, a)
    local p = cross(d, e2)
    local det = dot(e1, p)
    if math.abs(det) < 1e-12 then return nil end
    local inv = 1 / det
    local t = sub(o, a)
    local u = dot(t, p) * inv
    if u < 0 or u > 1 then return nil end
    local q = cross(t, e1)
    local v = dot(d, q) * inv
    if v < 0 or u + v > 1 then return nil end
    local dist = dot(e2, q) * inv
    if dist <= 0 then return nil end
    return dist
end

-----------------------------------------------------------------------------
-- Files
-----------------------------------------------------------------------------

local function norm_path(p)
    p = (p or ""):gsub("\\", "/")
    local out = {}
    for part in p:gmatch("[^/]+") do
        if part == ".." and #out > 0 and out[#out] ~= ".." then
            out[#out] = nil
        elseif part ~= "." then
            out[#out + 1] = part
        end
    end
    local lead = p:match("^/") and "/" or ""
    return lead .. table.concat(out, "/")
end

local CURSORS = {
    four_arrows = "xplm_CursorFourArrows", hand = "xplm_CursorHandle", button = "xplm_CursorButton",
    rotate_small = "xplm_CursorRotateSmall", rotate_small_left = "xplm_CursorRotateSmallLeft",
    rotate_small_right = "xplm_CursorRotateSmallRight", rotate_medium = "xplm_CursorRotateMedium",
    rotate_medium_left = "xplm_CursorRotateMediumLeft", rotate_medium_right = "xplm_CursorRotateMediumRight",
    rotate_large = "xplm_CursorRotateLarge", rotate_large_left = "xplm_CursorRotateLargeLeft",
    rotate_large_right = "xplm_CursorRotateLargeRight", up_down = "xplm_CursorUpDown", down = "xplm_CursorDown",
    up = "xplm_CursorUp", left_right = "xplm_CursorLeftRight", left = "xplm_CursorLeft", right = "xplm_CursorRight",
    arrow = "xplm_CursorArrow",
}

local function cursor_id(name)
    local key = CURSORS[name or ""] or "xplm_CursorHandle"
    return (XPLMCursorStatus and XPLMCursorStatus[key]) or 0
end

-- manipulator line -> { kind = "hold" | "pair", axis = "x" | "y", cursor, cmds = { name... } }
local function parse_manip(p)
    local k = p[1]
    if k == "ATTR_manip_command" or k == "ATTR_manip_command_knob2" then
        return { kind = "hold", cursor = p[2], cmds = { p[3] } }
    elseif k == "ATTR_manip_command_switch_left_right" or k == "ATTR_manip_command_switch_left_right2"
        or k == "ATTR_manip_command_knob" then
        return { kind = "pair", axis = "x", cursor = p[2], cmds = { p[3], p[4] } }
    elseif k == "ATTR_manip_command_switch_up_down" or k == "ATTR_manip_command_switch_up_down2" then
        return { kind = "pair", axis = "y", cursor = p[2], cmds = { p[3], p[4] } }
    end
    return nil
end

-- GMC507.obj manipulator batches, vertices in OBJ-local metres incl. static ANIM_trans
local function read_obj(path)
    local f = io.open(path, "r")
    if not f then return nil, "cannot open " .. path end
    local vt, idx, batches = {}, {}, {}
    local stack = { { 0, 0, 0 } }
    local manip, top_group, group_seq = nil, 0, 0
    for line in f:lines() do
        local p = {}
        for w in line:gmatch("%S+") do p[#p + 1] = w end
        local k = p[1]
        if k == "VT" then
            vt[#vt + 1] = { tonumber(p[2]), tonumber(p[3]), tonumber(p[4]) }
        elseif k == "IDX" or k == "IDX10" then
            for i = 2, #p do idx[#idx + 1] = tonumber(p[i]) end
        elseif k == "ANIM_begin" then
            if #stack == 1 then group_seq = group_seq + 1; top_group = group_seq end
            local t = stack[#stack]
            stack[#stack + 1] = { t[1], t[2], t[3] }
        elseif k == "ANIM_end" then
            stack[#stack] = nil
            if #stack == 1 then top_group = 0 end
        elseif k == "ANIM_trans" then
            local t = stack[#stack]
            t[1], t[2], t[3] = t[1] + tonumber(p[2]), t[2] + tonumber(p[3]), t[3] + tonumber(p[4])
        elseif k and k:sub(1, 11) == "ATTR_manip_" then
            manip = (k ~= "ATTR_manip_none") and parse_manip(p) or nil
            if k ~= "ATTR_manip_none" and not manip then log("pick: unsupported manipulator ignored: " .. k) end
        elseif k == "TRIS" and manip then
            local first, count = tonumber(p[2]), tonumber(p[3])
            local off = stack[#stack]
            local tris = {}
            for i = first, first + count - 1, 3 do
                local tri = {}
                for j = 0, 2 do
                    local v = vt[idx[i + j + 1] + 1]
                    tri[j + 1] = { v[1] + off[1], v[2] + off[2], v[3] + off[3] }
                end
                tris[#tris + 1] = tri
            end
            batches[#batches + 1] = {
                kind = manip.kind, axis = manip.axis, cursor = manip.cursor, cmd_names = manip.cmds,
                tris = tris,
                -- batches outside any animation are their own group
                -- GMC507: the whole unit is one group (one window, one outline)
                group = 1,
            }
        end
    end
    f:close()
    return batches
end

local function read_acf(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local obja = {}
    local root = {}
    for line in f:lines() do
        local n, key, val = line:match("^P _obja/(%d+)/(%S+) (.*)$")
        if n then
            n = tonumber(n)
            obja[n] = obja[n] or {}
            obja[n][key] = val:gsub("%s+$", "")
        else
            local k2, v2 = line:match("^P acf/(%S+) (.*)$")
            if k2 == "_cgY" or k2 == "_cgZ" then root[k2] = tonumber(v2) end
        end
    end
    f:close()
    return obja, root
end

local function file_contains(path, needle)
    local f = io.open(path, "r")
    if not f then return false end
    local s = f:read("*a")
    f:close()
    return s:find(needle, 1, true) ~= nil
end

-----------------------------------------------------------------------------
-- Datarefs
-----------------------------------------------------------------------------

local function find(name)
    local h = XPLMFindDataRef(name)
    if h == nil then log("pick: dataref not found: " .. name) end
    return h
end

local scratch = {}

-- "path[3]" or "path" -> number, any type
local function read_any(h, index)
    if h == nil then return 0 end
    local t = XPLMGetDataRefTypes(h)
    if index then
        if t % 16 >= 8 then -- float array bit
            if XPLMGetDatavf(h, scratch, index, 1) == 1 then return scratch[1] or 0 end
        elseif t % 32 >= 16 then
            if XPLMGetDatavi(h, scratch, index, 1) == 1 then return scratch[1] or 0 end
        end
        return 0
    end
    if t % 4 >= 2 then return XPLMGetDataf(h) end
    if t % 2 >= 1 then return XPLMGetDatai(h) end
    if t % 8 >= 4 then return XPLMGetDatad(h) end
    return 0
end

local function hide_ref(spec)
    if not spec or spec == "" or spec == "none" then return nil end
    local name, index = spec:match("^(.-)%[(%d+)%]$")
    name = name or spec
    local h = XPLMFindDataRef(name)
    if h == nil then return nil end
    return { h = h, index = index and tonumber(index) or nil }
end

-----------------------------------------------------------------------------
-- Camera
-----------------------------------------------------------------------------

local cam = { ok = false }
local proj_m = {}

-- The camera of the last frame drawn (CG frame), read in a window's draw
-- callback: pos, axes, projection, t (XPLMGetElapsedTime, s).
local drawn = { t = nil }
-- Older than this (no window drawn for a while): the head and the flight loop.
local DRAWN_MAX_AGE_S = 0.25
-- A drawn camera this far from the pilot's head is not the cockpit's (a G-load
-- or head-tracking move is centimetres).
local DRAWN_MAX_OFF_M = 0.5
-- Older than DRAWN_MAX_AGE_S but younger than this: the head plus the last
-- drawn offset from it (windows that step aside stop the readings, and a jump
-- back to the head would move the outline).
local DRAWN_HOLD_S = 2

local function num(x) return tonumber(tostring(x)) or 0 end

local function now() return XPLMGetElapsedTime and num(XPLMGetElapsedTime()) or nil end

local function bounds()
    local b = XPLMGetScreenBoundsGlobal()
    if type(b) == "table" then
        return num(b.outLeft or b[1]), num(b.outTop or b[2]), num(b.outRight or b[3]), num(b.outBottom or b[4])
    end
    return 0, 0, 0, 0
end

-- mouse in global boxels, or nil
local function mouse_xy()
    if not XPLMGetMouseLocationGlobal then return nil end
    local m = XPLMGetMouseLocationGlobal()
    if type(m) ~= "table" then return nil end
    return num(m.outX or m[1]), num(m.outY or m[2])
end

-- The screen bounds taken for the 3D view fit X-Plane's window: false when they
-- do not (more than 2 % apart in shape: a multi-monitor or an odd windowed /
-- high-DPI layout, where the mouse ray would miss the unit).
-- 2026-11-13: a table (the GTX327 form): now = last verdict, logged_* = said once per load,
-- l/t/r/b/since/asked/monitors/counted = the monitor count and what it was asked for.
local view_fits = { now = nil, logged_off = false, logged_on = false }

-- The projection X-Plane really used for the last 3D frame. It includes the
-- mouse-wheel zoom, which field_of_view_deg does not (zoomed 72.5 deg showed
-- as 38 deg). OpenGL column-major: m[0] = 1/tan_h, m[5] = 1/tan_v, m[8]/m[9]
-- = frustum shift. Into c; false if not readable.
local function read_projection(c)
    local m = proj_m
    local ok = dr.proj and XPLMGetDatavf(dr.proj, m, 0, 16) == 16
        and m[1] and m[6] and m[1] > 0.05 and m[6] > 0.05 and m[11] and m[11] < 0
    if not ok then return false end
    c.tan_h, c.tan_v = 1 / m[1], 1 / m[6]
    c.shift_x, c.shift_y = -m[9], -m[10]
    return true
end

-- How many monitors X-Plane runs full screen on (0 in a window); nil if it cannot say.
-- Ported from gtx327_pick.lua (2026-11-13), with these differences: the FIRST look at a set of
-- bounds asks at once (a later change waits MONITORS_SETTLE_S, so a window dragged to a new size
-- asks once, not every frame), and while it waits the answer is nil with view_fits.asked false
-- (pending), not the last count. Always the one count_monitor: xLua 2.0.0a1 keeps every
-- function handed to the SDK.
local MONITORS_SETTLE_S = 1
local function count_monitor() view_fits.counted = view_fits.counted + 1 end
local function fullscreen_monitors(l, t, r, b)
    local v = view_fits
    if v.l ~= l or v.t ~= t or v.r ~= r or v.b ~= b then
        local first = (v.l == nil)
        v.l, v.t, v.r, v.b, v.since, v.asked, v.monitors = l, t, r, b, now(), false, nil
        if first then v.since = nil end
    end
    if not v.asked then
        local tn = now()
        if tn and v.since and tn >= v.since and tn - v.since < MONITORS_SETTLE_S then return nil end
        v.asked, v.monitors, v.counted = true, nil, 0
        if XPLMGetAllMonitorBoundsGlobal and pcall(XPLMGetAllMonitorBoundsGlobal, count_monitor, nil) then
            v.monitors = v.counted
        end
    end
    return v.monitors
end

local function update_camera()
    cam.ok = false
    if XPLMGetDatai(dr.view_type) ~= 1026 then return end          -- 3D cockpit only
    if dr.vr and XPLMGetDatai(dr.vr) ~= 0 then return end
    local l, t, r, b = bounds()
    if r - l < 10 or t - b < 10 then return end
    local ww, wh = XPLMGetDatai(dr.win_w), XPLMGetDatai(dr.win_h)
    -- More than 2 % apart in shape: the global desktop is not the 3D view (a full-screen X-Plane
    -- over several monitors, or an odd windowed / high-DPI layout): the click window would sit
    -- beside the keys, over something else, so no clicks. Same shape is not enough: 2 x 2 equal
    -- monitors are 16:9 too. Sizes cannot be compared (desktop in boxels, 3D view in pixels,
    -- 150 % / 200 % UI), so also ask X-Plane how many monitors it fills. In doubt (it cannot
    -- say) the clicks stay off; while the answer is pending after a size change they stay off
    -- without a log line.
    local shape_ok = not (ww > 0 and wh > 0) or math.abs((r - l) / (t - b) / (ww / wh) - 1) <= 0.02
    local mons = shape_ok and fullscreen_monitors(l, t, r, b) or nil
    local pending = shape_ok and mons == nil and not view_fits.asked
    local many = mons ~= nil and mons > 1
    local unknown = shape_ok and mons == nil and view_fits.asked
    local fits = shape_ok and mons ~= nil and not many
    if pending then return end
    if fits ~= view_fits.now then
        if not fits and not view_fits.logged_off then
            view_fits.logged_off = true
            log(string.format("pick: 3D clicks off: the screen is %.0f x %.0f but X-Plane's 3D view %.0f x %.0f%s;"
                .. " the popup and the commands still work.", r - l, t - b, ww, wh,
                (many and string.format(", full screen on %d monitors", mons))
                or (unknown and ", and X-Plane cannot say how many monitors it fills")
                or " (several monitors?)"))
        elseif fits and view_fits.now == false and not view_fits.logged_on then
            view_fits.logged_on = true
            log(string.format("pick: 3D clicks back on: screen and 3D view both %.0f x %.0f.", ww, wh))
        end
        view_fits.now = fits
    end
    if not fits then return end
    local aspect = (ww > 0 and wh > 0) and (ww / wh) or ((r - l) / (t - b))
    cam.l, cam.t, cam.r, cam.b = l, t, r, b
    if not read_projection(cam) then
        cam.tan_h = tan(rad(XPLMGetDataf(dr.fov) * 0.5))
        cam.tan_v = cam.tan_h / aspect
        cam.shift_x = XPLMGetDataf(dr.fov_hr) * 2      -- frustum shift, 1 = one screen width
        cam.shift_y = XPLMGetDataf(dr.fov_vr) * 2
    end
    -- the reading from the last drawn frame, when it is fresh
    local tn = now()
    if drawn.t and tn and tn >= drawn.t and tn - drawn.t <= DRAWN_MAX_AGE_S then
        cam.pos, cam.ax_r, cam.ax_u, cam.ax_b = drawn.pos, drawn.ax_r, drawn.ax_u, drawn.ax_b
        if drawn.tan_h then
            cam.tan_h, cam.tan_v, cam.shift_x, cam.shift_y = drawn.tan_h, drawn.tan_v, drawn.shift_x, drawn.shift_y
        end
        cam.ok = true
        return
    end
    -- position: the pilot's head in the aircraft frame (without the G-loaded
    -- camera's movement), plus the last drawn offset for a while
    cam.pos = { XPLMGetDataf(dr.hx), XPLMGetDataf(dr.hy), XPLMGetDataf(dr.hz) }
    if drawn.off and tn and tn >= drawn.t and tn - drawn.t <= DRAWN_HOLD_S then
        cam.pos = add(cam.pos, drawn.off)
    end
    -- orientation: the camera X-Plane really rendered (world view angles, which
    -- include the aircraft attitude), brought into the aircraft frame. The head
    -- angles alone were off by ~25 px at large head yaw with the aircraft pitched.
    local vh, vp, vr = XPLMGetDataf(dr.vhdg), XPLMGetDataf(dr.vpitch), XPLMGetDataf(dr.vroll)
    local ah, ap, ar = XPLMGetDataf(dr.apsi), XPLMGetDataf(dr.athe), XPLMGetDataf(dr.aphi)
    local function axis(v) return to_child(to_parent(v, vh, vp, vr), ah, ap, ar) end
    cam.ax_r, cam.ax_u, cam.ax_b = axis({ 1, 0, 0 }), axis({ 0, 1, 0 }), axis({ 0, 0, 1 })
    cam.ok = true
end

-- In a window's draw callback: the camera of the frame on screen. The view
-- angles and the attitude of the same frame give the axes, and the projection
-- of the same frame goes with them (a zoom in progress). Position: view_x/y/z
-- minus local_x/y/z turned into the aircraft frame (the head moved by the
-- G-loaded camera, head tracking, a view change on its way); the pilot's head
-- (exact) when that is within twice the float step of view_x/y/z (millimetres
-- far from the local origin) or not the cockpit camera.
local function capture_camera()
    if XPLMGetDatai(dr.view_type) ~= 1026 then return end
    local t = now()
    if not t then return end
    local vh, vp, vr = XPLMGetDataf(dr.vhdg), XPLMGetDataf(dr.vpitch), XPLMGetDataf(dr.vroll)
    local ah, ap, ar = XPLMGetDataf(dr.apsi), XPLMGetDataf(dr.athe), XPLMGetDataf(dr.aphi)
    local function axis(v) return to_child(to_parent(v, vh, vp, vr), ah, ap, ar) end
    local head = { XPLMGetDataf(dr.hx), XPLMGetDataf(dr.hy), XPLMGetDataf(dr.hz) }
    local pos = head
    if dr.vx and dr.vy and dr.vz and dr.lx and dr.ly and dr.lz then
        local vx, vy, vz = XPLMGetDataf(dr.vx), XPLMGetDataf(dr.vy), XPLMGetDataf(dr.vz)
        -- local_x/y/z as doubles (a float drops millimetres)
        local getd = XPLMGetDatad or XPLMGetDataf
        local p = to_child({ vx - getd(dr.lx), vy - getd(dr.ly), vz - getd(dr.lz) }, ah, ap, ar)
        local off = sub(p, head)
        local d = math.sqrt(dot(off, off))
        local step = math.max(math.abs(vx), math.abs(vy), math.abs(vz)) / 8388608      -- 2^-23
        if d > 2 * step and d <= DRAWN_MAX_OFF_M then
            pos = p
            if not drawn.moved then
                drawn.moved = true
                log(string.format("pick: camera from the drawn view (%.0f mm from the pilot's head)", d * 1000))
            end
        end
    end
    drawn.off = sub(pos, head)
    drawn.pos, drawn.t = pos, t
    drawn.ax_r, drawn.ax_u, drawn.ax_b = axis({ 1, 0, 0 }), axis({ 0, 1, 0 }), axis({ 0, 0, 1 })
    if not read_projection(drawn) then drawn.tan_h = nil end
    -- the clicks that come before the next flight loop
    if cam.ok then
        cam.pos, cam.ax_r, cam.ax_u, cam.ax_b = drawn.pos, drawn.ax_r, drawn.ax_u, drawn.ax_b
        if drawn.tan_h then
            cam.tan_h, cam.tan_v, cam.shift_x, cam.shift_y = drawn.tan_h, drawn.tan_v, drawn.shift_x, drawn.shift_y
        end
    end
end

-- CG-frame vector -> camera frame (x right, y up, z toward the viewer)
local function cam_local(v)
    return { dot(v, cam.ax_r), dot(v, cam.ax_u), dot(v, cam.ax_b) }
end

-- CG-frame point -> global boxels, or nil if behind the camera
local function project(p)
    local c = cam_local(sub(p, cam.pos))
    if c[3] > -1e-4 then return nil end
    local nx = (c[1] / -c[3]) / cam.tan_h + cam.shift_x
    local ny = (c[2] / -c[3]) / cam.tan_v + cam.shift_y
    return cam.l + (nx * 0.5 + 0.5) * (cam.r - cam.l), cam.b + (ny * 0.5 + 0.5) * (cam.t - cam.b)
end

-- global boxels -> ray (origin, dir) in the CG frame
local function mouse_ray(x, y)
    local nx = ((x - cam.l) / (cam.r - cam.l)) * 2 - 1 - cam.shift_x
    local ny = ((y - cam.b) / (cam.t - cam.b)) * 2 - 1 - cam.shift_y
    local a, b = nx * cam.tan_h, ny * cam.tan_v
    local d = {
        a * cam.ax_r[1] + b * cam.ax_u[1] - cam.ax_b[1],
        a * cam.ax_r[2] + b * cam.ax_u[2] - cam.ax_b[2],
        a * cam.ax_r[3] + b * cam.ax_u[3] - cam.ax_b[3],
    }
    return cam.pos, d
end

local function slot_visible(s)
    if not s.hide then return true end
    return read_any(s.hide.h, s.hide.index) == 0
end

local function to_cg(s, v) return add(to_parent(v, s.psi, s.the, s.phi), s.base) end

-- 2D convex hull (monotone chain), counter-clockwise, of points { x, y }
local function hull2d(pts)
    table.sort(pts, function(a, b) return a[1] < b[1] or (a[1] == b[1] and a[2] < b[2]) end)
    if #pts < 3 then return pts end
    local function turn(o, a, b) return (a[1] - o[1]) * (b[2] - o[2]) - (a[2] - o[2]) * (b[1] - o[1]) end
    local h = {}
    for i = 1, #pts do
        while #h >= 2 and turn(h[#h - 1], h[#h], pts[i]) <= 0 do h[#h] = nil end
        h[#h + 1] = pts[i]
    end
    local lower = #h + 1
    for i = #pts - 1, 1, -1 do
        while #h >= lower and turn(h[#h - 1], h[#h], pts[i]) <= 0 do h[#h] = nil end
        h[#h + 1] = pts[i]
    end
    h[#h] = nil
    return h
end

-- inside a counter-clockwise convex polygon, or less than pad boxels outside
-- it (the window is back before a quick click right at the edge)
local function in_hull(h, x, y, pad)
    if #h < 3 then return false end
    for i = 1, #h do
        local a, b = h[i], h[i % #h + 1]
        local ex, ey = b[1] - a[1], b[2] - a[2]
        if ex * (y - a[2]) - ey * (x - a[1]) < -pad * math.sqrt(ex * ex + ey * ey) then return false end
    end
    return true
end

-----------------------------------------------------------------------------
-- Hit test
-----------------------------------------------------------------------------

-- nearest manipulator hit for a group: batch, slot, distance along the ray
local function hit_group(g, x, y)
    if not cam.ok then return nil end
    local o, d = mouse_ray(x, y)
    local best, bb, bs = nil, nil, nil
    for _, s in ipairs(slots) do
        if s.on and slot_visible(s) then
            -- ray into the object's frame
            local lo = to_child(sub(o, s.base), s.psi, s.the, s.phi)
            local ld = to_child(d, s.psi, s.the, s.phi)
            for _, b in ipairs(g.batches) do
                for _, tri in ipairs(b.tris) do
                    local dist = ray_tri(lo, ld, tri[1], tri[2], tri[3])
                    if dist and (not best or dist < best) then best, bb, bs = dist, b, s end
                end
            end
        end
    end
    return bb, bs, best
end

-- The nearest control under the mouse in any group. The windows are the
-- groups' screen rectangles, so they can overlap (seen at an angle, one
-- group's rectangle reaches over the other's controls), and the window that
-- gets a click is not always the group's own: a click must find its control
-- whichever window receives it. Returns batch, slot, group.
local function hit_any(x, y)
    local best, bb, bs, bg = nil, nil, nil, nil
    for _, o in ipairs(groups) do
        local b, s, d = hit_group(o, x, y)
        if b and (not best or d < best) then best, bb, bs, bg = d, b, s, o end
    end
    return bb, bs, bg
end

-- which command of a "pair" batch: screen side of the batch centre
local function pair_index(b, s, x, y)
    local cx, cy = project(to_cg(s, b.center))
    if not cx then return 1 end
    if b.axis == "y" then return (y >= cy) and 1 or 2 end
    return (x >= cx) and 1 or 2
end

-- GMC507: the mouse wheel acts on the pair under the mouse only. (The G5 file
-- falls back to the first pair of the group; here the group is the whole unit,
-- so that would turn the HDG ring from over a key.)
local function wheel_batch(g, b)
    if b.kind == "pair" then return b end
    return nil
end

-----------------------------------------------------------------------------
-- Window callbacks
-----------------------------------------------------------------------------

local function end_active()
    if active then
        XPLMCommandEnd(active.cmd)
        active = nil
    end
end

local function on_draw(win, g)
    -- invisible: the window only catches the mouse over the GMC 507 controls, and
    -- reads the camera of the frame on screen
    local ok, err = pcall(capture_camera)
    if not ok and not drawn.err then
        drawn.err = true
        log("pick: camera capture error " .. tostring(err))
    end
end

local function on_click(win, x, y, mouse, g)
    local ok, ret = pcall(function()
        if mouse == XPLMMouseStatus.xplm_MouseDown then
            end_active()
            local b, s = hit_any(x, y)
            if not b then return config.pick_pass_misses ~= 0 and 0 or 1 end
            local i = (b.kind == "pair") and pair_index(b, s, x, y) or 1
            local c = b.cmds[i]
            if c then
                XPLMCommandBegin(c)
                active = { cmd = c }
            end
            if config.pick_debug ~= 0 then log("pick: " .. tostring(b.cmd_names[i])) end
            return 1
        elseif mouse == XPLMMouseStatus.xplm_MouseUp then
            end_active()
        end
        return 1
    end)
    if not ok then
        log("pick: click error " .. tostring(ret))
        end_active()
        return 1
    end
    return ret
end

local function on_cursor(win, x, y, g)
    local ok, ret = pcall(function()
        local b, s = hit_any(x, y)
        if not b then return XPLMCursorStatus.xplm_CursorDefault end
        local name = b.cursor or "hand"
        if b.kind == "pair" and name:match("^rotate_%a+$") and b.axis == "x" then
            name = name .. ((pair_index(b, s, x, y) == 1) and "_right" or "_left")
        end
        return cursor_id(name)
    end)
    if not ok then return 0 end
    return ret
end

local function on_wheel(win, x, y, wheel, clicks, g)
    local ok, ret = pcall(function()
        local b, _, bg = hit_any(x, y)
        if not b then return false end
        local w = wheel_batch(bg, b)
        if w and wheel == 0 and clicks ~= 0 then
            -- X-Plane's native rule for every pair (rings and pitch wheel): scroll up = the first
            -- command, scroll down = the second. Pitch wheel: first = wheel_dn, so scroll up = NOSE DN
            -- (as in the SR22 / SF50; Eric, 2026-11-13).
            local c = (clicks > 0) and w.cmds[1] or w.cmds[2]
            for _ = 1, math.min(math.abs(clicks), 10) do XPLMCommandOnce(c) end
        end
        return true     -- consume over the GMC 507 controls
    end)
    if not ok then return true end
    return ret
end

-----------------------------------------------------------------------------
-- Public
-----------------------------------------------------------------------------

function P.init(util, cfg)
    U, config = util, cfg
    log = U.log
end

-- obj_path: this package's GMC507.obj; acf_path: the user aircraft
function P.load(obj_path, acf_path)
    -- GMC507: parsed once; a second Enable keeps the windows made the first time
    if loaded == obj_path .. "|" .. acf_path and #groups > 0 then return end
    if #groups > 0 then P.destroy() end
    loaded = nil
    slots, groups = {}, {}
    status = "off"
    if config.pick_mode == 0 then
        status = "disabled in config.ini"
        log("pick: " .. status)
        return
    end
    local obja, root = read_acf(acf_path)
    if not obja then
        status = "cannot read " .. acf_path
        log("pick: " .. status)
        return
    end
    local acf_dir = norm_path(acf_path):match("^(.*)/[^/]*$") or ""
    local cg = { 0, (root._cgY or 0) * FT, (root._cgZ or 0) * FT }
    local function resolve(file) return norm_path(acf_dir .. "/objects/" .. file) end

    -- which slots attach GMC507.obj: this package's file, else any file named GMC507.obj
    local want = string.lower(norm_path(obj_path))
    local matches, cockpit_file = {}, nil
    for n, o in pairs(obja) do
        local file = o._v10_att_file_stl
        local flags = tonumber(o._obj_flags or "0") or 0
        if file and (flags % 4096) >= 2048 then cockpit_file = resolve(file) end
        if file and string.lower(resolve(file)) == want then matches[#matches + 1] = n end
    end
    if #matches == 0 then
        for n, o in pairs(obja) do
            local file = o._v10_att_file_stl
            if file and string.lower(resolve(file)):match("/gmc507%.obj$") then
                matches[#matches + 1] = n
                obj_path = resolve(file)
            end
        end
    end
    if #matches == 0 then
        status = "GMC507.obj is not attached in " .. acf_path
        log("pick: " .. status)
        return
    end

    local batches, err = read_obj(obj_path)
    if not batches then
        status = err
        log("pick: " .. err)
        return
    end
    local injected = cockpit_file and file_contains(cockpit_file, "GMC507 2026 click regions") or false
    -- X-Plane's build, e.g. 124418 for 12.4.4-r1 (0 if unknown: then the clickable box is trusted)
    local hb = XPLMFindDataRef("sim/version/xplane_internal_version")
    local build = hb and XPLMGetDatai(hb) or 0
    table.sort(matches)
    for _, n in ipairs(matches) do
        local o = obja[n]
        local flags = tonumber(o._obj_flags or "0") or 0
        local s = {
            n = n,
            base = {
                (tonumber(o._v10_att_x_acf_prt_ref) or 0) * FT - cg[1],
                (tonumber(o._v10_att_y_acf_prt_ref) or 0) * FT - cg[2],
                (tonumber(o._v10_att_z_acf_prt_ref) or 0) * FT - cg[3],
            },
            psi = tonumber(o._v10_att_psi_ref) or 0,
            the = tonumber(o._v10_att_the_ref) or 0,
            phi = tonumber(o._v10_att_phi_ref) or 0,
            hide = hide_ref(o._obj_hide_dataref),
            on = true,
        }
        if (flags % 4096) >= 2048 then
            s.on, s.why = false, "slot is the cockpit object (native clicks)"
        elseif (flags % 32768) >= 16384 then
            -- Plane Maker's "clickable" box (bit 16384, X-Plane 12.4.4): X-Plane picks this slot's
            -- manipulators itself; picking it here as well would fire every command twice. An older
            -- X-Plane was never seen to do so, so there the box is ignored and the plugin picks.
            if build == 0 or build >= MIN_NATIVE_BUILD then
                s.on, s.why = false, "slot is clickable in Plane Maker (native clicks)"
            else
                s.why = string.format("slot is clickable, but X-Plane build %d is older than 12.4.4: plugin picking", build)
            end
        elseif injected and config.pick_mode ~= 2 then
            s.on, s.why = false, "cockpit object already has the GMC 507 click regions"
        end
        slots[#slots + 1] = s
        log(string.format("pick: %s slot %d at (%.3f, %.3f, %.3f) m from CG: %s", obj_path, n,
            s.base[1], s.base[2], s.base[3], s.why or "plugin picking"))
    end

    -- group the batches, resolve commands, cache vertices for the window rects
    local by_id = {}
    for _, b in ipairs(batches) do
        b.cmds = {}
        for i, name in ipairs(b.cmd_names) do b.cmds[i] = XPLMFindCommand(name) end
        local sx, sy, sz, n = 0, 0, 0, 0
        for _, tri in ipairs(b.tris) do
            for j = 1, 3 do sx, sy, sz, n = sx + tri[j][1], sy + tri[j][2], sz + tri[j][3], n + 1 end
        end
        b.center = { sx / n, sy / n, sz / n }
        local g = by_id[b.group]
        if not g then
            g = { batches = {}, corners = {}, rect = { 0, 0, 0, 0 } }
            by_id[b.group] = g
            groups[#groups + 1] = g
        end
        g.batches[#g.batches + 1] = b
        local lo, hi = { math.huge, math.huge, math.huge }, { -math.huge, -math.huge, -math.huge }
        for _, tri in ipairs(b.tris) do
            for j = 1, 3 do
                for k = 1, 3 do lo[k], hi[k] = math.min(lo[k], tri[j][k]), math.max(hi[k], tri[j][k]) end
            end
        end
        -- the batch's box corners: the points of the unit's outline (hull)
        for c = 0, (#b.tris > 0) and 7 or -1 do
            g.corners[#g.corners + 1] = { (c % 2 == 0) and lo[1] or hi[1], (c % 4 < 2) and lo[2] or hi[2],
                (c < 4) and lo[3] or hi[3] }
        end
    end
    loaded = obj_path .. "|" .. acf_path
    status = string.format("%d manipulator group(s), %d batch(es)", #groups, #batches)
    log("pick: " .. status)
end

function P.enable()
    if #groups == 0 then return end
    local any = false
    for _, s in ipairs(slots) do any = any or s.on end
    if not any then return end
    view_fits.l = nil       -- ask the monitor count again after a Disable / Enable
    dr.view_type = find("sim/graphics/view/view_type")
    dr.vr = XPLMFindDataRef("sim/graphics/VR/enabled")
    dr.win_w = find("sim/graphics/view/window_width")
    dr.win_h = find("sim/graphics/view/window_height")
    dr.fov = find("sim/graphics/view/field_of_view_deg")
    dr.fov_hr = find("sim/graphics/view/field_of_view_horizontal_ratio")
    dr.fov_vr = find("sim/graphics/view/field_of_view_vertical_ratio")
    dr.proj = find("sim/graphics/view/projection_matrix_3d")
    dr.vhdg = find("sim/graphics/view/view_heading")
    dr.vpitch = find("sim/graphics/view/view_pitch")
    dr.vroll = find("sim/graphics/view/view_roll")
    dr.apsi = find("sim/flightmodel/position/psi")
    dr.athe = find("sim/flightmodel/position/theta")
    dr.aphi = find("sim/flightmodel/position/phi")
    dr.hx = find("sim/graphics/view/pilots_head_x")
    dr.hy = find("sim/graphics/view/pilots_head_y")
    dr.hz = find("sim/graphics/view/pilots_head_z")
    -- the drawn camera (optional: without them the pilot's head is used)
    dr.vx = XPLMFindDataRef("sim/graphics/view/view_x")
    dr.vy = XPLMFindDataRef("sim/graphics/view/view_y")
    dr.vz = XPLMFindDataRef("sim/graphics/view/view_z")
    dr.lx = XPLMFindDataRef("sim/flightmodel/position/local_x")
    dr.ly = XPLMFindDataRef("sim/flightmodel/position/local_y")
    dr.lz = XPLMFindDataRef("sim/flightmodel/position/local_z")
    dr.hpsi = find("sim/graphics/view/pilots_head_psi")
    dr.hthe = find("sim/graphics/view/pilots_head_the")
    dr.hphi = find("sim/graphics/view/pilots_head_phi")
    for _, g in ipairs(groups) do
        -- GMC507: made once, kept across Disable / Enable (see P.destroy)
        if not g.win then g.win = XPLMCreateWindowEx({
            left = 0, top = 1, right = 1, bottom = 0,
            visible = false,
            drawWindowFunc = on_draw,
            handleMouseClickFunc = on_click,
            handleCursorFunc = on_cursor,
            handleMouseWheelFunc = on_wheel,
            refcon = g,
            decorateAsFloatingWindow = XPLMWindowDecoration.xplm_WindowDecorationNone,
            layer = XPLMWindowLayer.xplm_WindowLayerFlightOverlay,
        }) end
        g.shown, g.over = false, false
    end
    enabled = true
end

local function hide(g)
    if g.shown then
        XPLMSetWindowIsVisible(g.win, false)
        g.shown = false
    end
end

-- per frame: lay each window over its group's projected bounding box
function P.update()
    if not enabled then return end
    update_camera()
    local mx, my = mouse_xy()
    for _, g in ipairs(groups) do
        local l, t, r, b = nil, nil, nil, nil
        local over = false      -- the mouse is over the group's outline
        local outlines = {}
        if cam.ok and not active then
            for _, s in ipairs(slots) do
                if s.on and slot_visible(s) then
                    -- the click regions' box corners: the window rect and the outline.
                    -- A unit with a corner behind the camera is left out; it must not
                    -- hide the other unit's window.
                    local pts = {}
                    local sl, sr, sb, st = nil, nil, nil, nil
                    for _, v in ipairs(g.corners) do
                        local x, y = project(to_cg(s, v))
                        if not x then pts = nil; break end
                        sl = sl and math.min(sl, x) or x
                        sr = sr and math.max(sr, x) or x
                        sb = sb and math.min(sb, y) or y
                        st = st and math.max(st, y) or y
                        pts[#pts + 1] = { x, y }
                    end
                    if pts then
                        outlines[#outlines + 1] = pts
                        l = l and math.min(l, sl) or sl
                        r = r and math.max(r, sr) or sr
                        b = b and math.min(b, sb) or sb
                        t = t and math.max(t, st) or st
                    end
                end
            end
            -- the outline only matters with the mouse inside the window
            if l and mx and mx >= l - 2 and mx <= r + 2 and my >= b - 2 and my <= t + 2 then
                for _, pts in ipairs(outlines) do
                    over = over or in_hull(hull2d(pts), mx, my, 3)
                end
            end
        end
        if active then
            -- keep the window still while a click is held
        elseif l and r > cam.l and l < cam.r and t > cam.b and b < cam.t
            and (mx or (r - l) < (cam.r - cam.l) * 0.95) then
            -- no mouse position (no outline test): never a window over nearly
            -- the whole screen, which would swallow the host's clicks
            -- clipped to the screen: no size limit, a zoomed-in GMC 507 keeps its clicks
            l, b = math.max(math.floor(l) - 1, cam.l), math.max(math.floor(b) - 1, cam.b)
            r, t = math.min(math.ceil(r) + 1, cam.r), math.min(math.ceil(t) + 1, cam.t)
            g.rect = { l, t, r, b }
            XPLMSetWindowGeometry(g.win, l, t, r, b)
            if config.pick_debug ~= 0 then
                g.dbg = (g.dbg or 0) + 1
                if g.dbg % 60 == 1 then
                    log(string.format("pick: window %s  l %d t %d r %d b %d  (screen %d %d %d %d)",
                        tostring(g.batches[1].cmd_names[1]), l, t, r, b, cam.l, cam.t, cam.r, cam.b))
                    -- self-test: the projected centre of each batch must pick that batch
                    for _, bt in ipairs(g.batches) do
                        local s1 = slots[1]
                        for _, s in ipairs(slots) do if s.on then s1 = s break end end
                        local pt = bt.center
                        if bt.kind == "pair" then
                            -- rim: a point 90 % of the way to its outermost vertex (right side)
                            local far = pt
                            for _, tri in ipairs(bt.tris) do
                                for j = 1, 3 do if tri[j][1] > far[1] then far = tri[j] end end
                            end
                            pt = { pt[1] + (far[1] - pt[1]) * 0.9, pt[2], far[3] }
                        end
                        local px, py = project(to_cg(s1, pt))
                        local hb, hs = hit_group(g, px, py)
                        local side = (hb and hb.kind == "pair") and pair_index(hb, hs, px, py) or 1
                        log(string.format("pick: self-test %s at %.1f,%.1f -> %s", tostring(bt.cmd_names[1]),
                            px or -1, py or -1, hb and tostring(hb.cmd_names[side]) or "MISS"))
                    end
                end
            end
            if mx and not over and mx >= l and mx <= r and my >= b and my <= t then
                -- off the outline: step aside for the window or host below
                hide(g)
            else
                if not g.shown then
                    XPLMSetWindowIsVisible(g.win, true)
                    g.shown = true
                end
                -- onto the outline: in front of a neighbour's overlapping window
                if over and not g.over and XPLMBringWindowToFront then XPLMBringWindowToFront(g.win) end
            end
        else
            hide(g)
        end
        if not active then g.over = over end
    end
end

-- GMC507: Disable hides the windows and keeps them (no new xLua callbacks at the next Enable)
function P.disable()
    end_active()
    for _, g in ipairs(groups) do
        if g.win and g.shown then XPLMSetWindowIsVisible(g.win, false) end
        g.shown, g.over = false, false
    end
    enabled = false
end

-- GMC507: XPluginStop (and a reload with other files): remove the windows
function P.destroy()
    end_active()
    for _, g in ipairs(groups) do
        if g.win then
            XPLMDestroyWindow(g.win)
            g.win = nil
        end
    end
    groups, slots, loaded = {}, {}, nil
    enabled = false
end

function P.window_count()
    local n = 0
    for _, g in ipairs(groups) do if g.win then n = n + 1 end end
    return n
end

function P.status() return status end

return P
