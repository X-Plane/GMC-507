-- efd_motion.lua: eased motion for the moving 3D parts (keys, knob push, knob
-- turn). Pure Lua with no X-Plane calls and no other module: meant to be copied
-- unchanged into the other devices (G5, GTX327, GNC255, GMC507 ...) as their
-- shared motion feel (2026-12-07, demo on the EFD1000).
--
-- How it moves: every move is a cubic curve that starts and ends at rest
-- (ease-in and ease-out). A new input while a part is still moving starts a
-- new curve from where the part is, at the speed it already has, so there is
-- no jerk, no snap back and no queue: the part always heads for the latest
-- target. The starting speed is capped so the curve never passes the target
-- (no overshoot, no bounce back). Time is taken from dt, so the look is the
-- same at any frame rate; a long frame just lands further along the curve.
--
-- Use:
--   local Motion = load_module("efd_motion")
--   key = Motion.press()                 value = key:update(dt, is_down)     -- 0 up .. 1 down
--                                        key:hit() on each press start (a press and release
--                                        inside one frame, e.g. a keyboard or Web API command)
--   knob = Motion.knob(start_deg)        knob:turn(clicks * deg_per_click)
--                                        angle = knob:update(dt)             -- 0 .. 360
-- The knob angle wraps at 360: the OBJ's ANIM_rotate needs ANIM_keyframe_loop 360.

local M = {}

-- Tuning: the only numbers to change for a different feel. Seconds unless named.
M.KEY_PRESS_S = 0.08        -- a key (or a pushed knob) travels all the way down in this time
M.KEY_RELEASE_S = 0.12      -- and all the way back up in this time
M.KEY_MIN_DOWN_S = 0.08     -- a click shorter than this still shows a full press before it comes back
M.KNOB_TURN_S = 0.12        -- one knob move (one detent, or a burst of clicks in one frame) takes this long
M.KNOB_MAX_LAG_DEG = 90     -- in a very fast spin, once the knob trails the clicks by more than this it
                            -- turns faster (shorter moves) to catch up, still without jumps

-----------------------------------------------------------------------------
-- Tween: one value that eases toward a target, retargetable at any time
-----------------------------------------------------------------------------

local Tween = {}
Tween.__index = Tween

function M.tween(x)
    x = x or 0
    return setmetatable({ x = x, v = 0, p0 = x, p1 = x, m = 0, t = 0, d = 1 }, Tween)
end

-- head for target over duration seconds, keeping the current speed;
-- the same target again changes nothing (no restart while a key is held)
function Tween:to(target, duration)
    if target == self.p1 then return end
    local dist = target - self.x
    local m = self.v * duration   -- the curve's start slope, in value per curve
    -- speed toward the target is capped at 3 x the distance: up to that the curve
    -- never passes the target (at the cap it is a pure ease-out). Speed away from it
    -- (a reversal) is capped at 1 x the distance: the part carries on by at most about
    -- 5 % of the way back before it turns, smoothly
    if m * dist > 0 then
        if math.abs(m) > 3 * math.abs(dist) then m = 3 * dist end
    elseif math.abs(m) > math.abs(dist) then
        m = -dist
    end
    if dist == 0 then m = 0 end
    self.p0, self.p1, self.m, self.t, self.d = self.x, target, m, 0, math.max(duration, 1e-3)
end

-- jump: no motion (load, model switch)
function Tween:set(x)
    self.x, self.v, self.p0, self.p1, self.m, self.t = x, 0, x, x, 0, self.d
end

function Tween:update(dt)
    if self.t >= self.d then
        self.x, self.v = self.p1, 0
        return self.x
    end
    self.t = math.min(self.d, self.t + dt)
    local u = self.t / self.d
    local u2, u3 = u * u, u * u * u
    -- cubic Hermite: from p0 with slope m to p1 with slope 0
    local h00, h10, h01 = 2 * u3 - 3 * u2 + 1, u3 - 2 * u2 + u, 3 * u2 - 2 * u3
    local g00, g10, g01 = 6 * u2 - 6 * u, 3 * u2 - 4 * u + 1, 6 * u - 6 * u2
    self.x = h00 * self.p0 + h10 * self.m + h01 * self.p1
    self.v = (g00 * self.p0 + g10 * self.m + g01 * self.p1) / self.d
    return self.x
end

-- move every stored position by the same amount (the knob's wrap at 360)
function Tween:shift(by)
    self.x, self.p0, self.p1 = self.x + by, self.p0 + by, self.p1 + by
end

-----------------------------------------------------------------------------
-- Press: a key or a knob push, 0 = up, 1 = all the way down
-----------------------------------------------------------------------------

local Press = {}
Press.__index = Press

function M.press()
    -- down_s starts "long ago": a new key is at rest, not inside a quick click's min-down time
    -- (it was 0 until 12-07, which made every key dip once at load; found by the GMC507 project)
    return setmetatable({ tw = M.tween(0), was_down = false, down_s = math.huge, hit_pending = false }, Press)
end

-- a press began: shown in full even when it ends before the next update
function Press:hit()
    self.hit_pending = true
end

function Press:update(dt, down)
    -- the frame a press begins always aims down, however long that frame was
    -- (12 fps or a pause would otherwise use up the min-down time before it is tested)
    if (down and not self.was_down) or self.hit_pending then self.down_s = 0
    else self.down_s = self.down_s + dt end
    self.hit_pending = false
    self.was_down = down
    -- a quick click stays down for KEY_MIN_DOWN_S so it always reads as a press
    local target = (down or self.down_s < M.KEY_MIN_DOWN_S) and 1 or 0
    self.tw:to(target, target == 1 and M.KEY_PRESS_S or M.KEY_RELEASE_S)
    local x = self.tw:update(dt)
    -- the key bottoms out: a reversal at speed cannot push it past its travel
    if x < 0 or x > 1 then
        x = x < 0 and 0 or 1
        self.tw.x, self.tw.v = x, 0
    end
    return x
end

-----------------------------------------------------------------------------
-- Knob: a rotation in degrees, eased per move, shown 0..360
-----------------------------------------------------------------------------

local Knob = {}
Knob.__index = Knob

function M.knob(deg)
    return setmetatable({ tw = M.tween(deg or 0) }, Knob)
end

function Knob:turn(deg)
    if deg == 0 then return end
    local tw = self.tw
    local target = tw.p1 + deg
    -- very fast spin: beyond the max lag the move is shortened in proportion, so the
    -- knob speeds up (its speed carries over, no jump) and the lag stops growing
    local lag = math.abs(target - tw.x)
    local d = M.KNOB_TURN_S
    if lag > M.KNOB_MAX_LAG_DEG then d = d * M.KNOB_MAX_LAG_DEG / lag end
    tw:to(target, d)
end

function Knob:set(deg)
    self.tw:set(deg)
end

function Knob:update(dt)
    local tw = self.tw
    -- keep the numbers small: whole turns are invisible to a looped ANIM_rotate
    if tw.p1 > 3600 or tw.p1 < -3600 then tw:shift(-360 * math.floor(tw.p1 / 360)) end
    local x = tw:update(dt) % 360
    if x < 0 then x = x + 360 end
    return x
end

return M
