-- Car doors: CarSync v3 keeps Chassis + open doors simulating real PhysX natively on both Host and Client!
-- This module keeps ONLY lightweight smooth-shut re-welding (bWeld=true) so closed doors never dangle
-- and zero 16 ms/20 ms kinematic pose loops fight PhysX.
return function(ctx)
    local M, valid, kml = ctx.M, ctx.valid, ctx.kml
    local NONE = FName("None")

    function M.dw.clearTarget() end
    function M.dw.markOpen() end

    RegisterLoadMapPreHook(function() M.dw.ret = {} end)

    LoopInGameThreadWithDelay(16, function()
        if not next(M.dw.ret) then return end
        for key, tw in pairs(M.dw.ret) do
            local ok = pcall(function()
                local u = math.min(1, (os.clock() - tw.t0) / 0.3)
                u = u * u * (3 - 2 * u)
                tw.m:K2_SetRelativeLocationAndRotation(
                    kml():VLerp(tw.fl, tw.rest.loc, u),
                    kml():RLerp(tw.fr, tw.rest.rot, u, true),
                    false, {}, true
                )
                if u >= 1 then
                    if valid(tw.rest.parent) then
                        pcall(function() tw.m:K2_AttachToComponent(tw.rest.parent, NONE, 2, 2, 2, true) end)
                    end
                    M.dw.ret[key] = nil
                end
            end)
            if not ok then M.dw.ret[key] = nil end
        end
    end)

    return {}
end
