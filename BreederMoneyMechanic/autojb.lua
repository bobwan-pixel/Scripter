script_name('Breeder Money Mechanic')
script_author('Bobwan')
script_version('0.5.0-full-auto')

require 'lib.moonloader'

--[[
    Breeder Money Mechanic - single-file, full automation
    Target: GTA SA 1.0 US / SA-MP 0.3.7 R1 / MoonLoader (LuaJIT)

    Siklus otomatis:
      WAITING_FOR_WORK -> (pesan MARITIM) -> MOVING_TO_JOB -> ACTIVATING_JOB (Y)
      -> READING_LEVEL_DIALOG -> SELECTING_LEVEL -> MOVING_TO_CHECKPOINT
      -> COMPLETING_TASK (N satu kali) -> DETECTING_COMPLETION
      -> (checkpoint baru: ulangi) / (pesan selesai) -> RETURNING_TO_AFK
      -> WAITING_FOR_WORK

    API yang dipakai dan status verifikasinya (lihat README untuk detail):
      Terverifikasi di dokumentasi MoonLoader:
        setVirtualKeyDown(vkey, down)      -> menekan Y / N
        processLineOfSight(...)            -> cek penghalang untuk detour A*
      Dipakai dengan deteksi saat runtime (type(fn) == 'function'), belum
      terverifikasi dokumentasinya, harus diuji di game:
        taskGoToCoordAnyMeans, taskFollowPathNodesToCoord,
        sampIsChatInputActive, sampSetCurrentDialogListItem,
        sampGetCurrentDialogListItem, sampGetListboxItemsCount,
        sampCloseCurrentDialogWithButton, event samp.events
        onSetCheckpoint / onSetRaceCheckpoint / onDisable*Checkpoint

    Navigasi bertingkat saat karakter macet:
      1) kirim ulang task jalan, 2) task path-node ped (jika tersedia),
      3) rute alternatif A* berbasis processLineOfSight (maks. 2 kali),
      lalu berhenti aman dengan status ERROR.
]]

local okSampev, sampev = pcall(require, 'samp.events')
local okImgui, imgui = pcall(require, 'mimgui')
local okInicfg, inicfg = pcall(require, 'inicfg')

local VK_Y, VK_N = 0x59, 0x4E

local defaults = {
    general = {
        enabled = false,
        target_level = 1,
        auto_walk = true,
        auto_return_afk = true,
        auto_select_level = true,
        auto_keys = true,
        auto_detour = true,
        use_path_nodes = true,
        key_hold_ms = 90,
        completion_pattern = 'JOB_COMPLETED',
        maritim_pattern = '[MARITIM] You can now work again as a Breeder.'
    },
    coordinates = {
        job_set = false,
        job_x = 0.0,
        job_y = 0.0,
        job_z = 0.0,
        afk_set = false,
        afk_x = 0.0,
        afk_y = 0.0,
        afk_z = 0.0
    },
    stats = {
        completed = 0
    }
}

local cfg = defaults
if okInicfg then
    local loaded = inicfg.load(defaults, 'BreederMoneyMechanic')
    if type(loaded) == 'table' then cfg = loaded end
    inicfg.save(cfg, 'BreederMoneyMechanic')
end

local STATE = {
    IDLE = 'IDLE',
    WAITING_FOR_WORK = 'WAITING_FOR_WORK',
    MOVING_TO_JOB = 'MOVING_TO_JOB',
    ACTIVATING_JOB = 'ACTIVATING_JOB',
    READING_LEVEL_DIALOG = 'READING_LEVEL_DIALOG',
    SELECTING_LEVEL = 'SELECTING_LEVEL',
    MOVING_TO_CHECKPOINT = 'MOVING_TO_CHECKPOINT',
    COMPLETING_TASK = 'COMPLETING_TASK',
    DETECTING_COMPLETION = 'DETECTING_COMPLETION',
    RETURNING_TO_AFK = 'RETURNING_TO_AFK',
    ERROR = 'ERROR',
    STOPPED = 'STOPPED'
}

-- Semua timeout dalam detik.
local TIMEOUT = {
    KEY_CONFIRM = 5,         -- tunggu hasil Y sebelum boleh kirim ulang
    Y_MAX_ATTEMPTS = 2,      -- maksimal penekanan Y per siklus
    KEY_SEND_WAIT = 6,       -- tunggu kondisi input aman (tanpa dialog/chat)
    LEVEL_DIALOG = 8,        -- dialog level -> highlight terkonfirmasi
    LEVEL_MANUAL = 60,       -- idem, jika Auto Select dimatikan
    CHECKPOINT_AFTER_LEVEL = 10,
    AFTER_N = 15,            -- respons server setelah N
    AFTER_N_MANUAL = 60,
    ACTIVATE_MANUAL = 90,
    NAV_STUCK = 4,           -- tanpa gerak berarti -> recovery
    NAV_TOTAL = 180          -- batas total satu navigasi
}

local function newCycle()
    return {
        active = false,
        yAttempts = 0,
        keySentAt = nil,
        pendingKey = nil,
        levelDone = false,
        levelDoneAt = 0,
        arrivedCp = nil
    }
end

local runtime = {
    state = STATE.IDLE,
    stateSince = os.clock(),
    status = 'Ready. Automation is disabled.',
    showWindow = false,
    emergency = false,
    keyBusy = false,
    maritimPending = false,
    cpEpoch = 0,
    cycle = newCycle(),
    checkpoint = { active = false, x = 0.0, y = 0.0, z = 0.0, radius = 0.0 },
    lastDialog = nil,
    lastChat = '',
    lastMaritimAt = 0,
    lastCompletionAt = -100,
    lastError = '',
    navigation = {
        active = false, id = 0, target = nil, purpose = nil, manual = false,
        lastX = nil, lastY = nil, lastZ = nil, lastProgressAt = 0, startedAt = 0,
        stage = 0, detours = 0, planning = false, route = nil, routeIdx = 1
    },
    parsedDialogRows = {},
    dialogRecognized = false,
    dialogTargetRow = nil,
    dialogSelectionVerified = false,
    dialogSelectionIndex = nil,
    dialogAutoPending = false,
    dialogAutoAttempted = false,
    initialized = false
}

------------------------------------------------------------------------
-- Util dasar
------------------------------------------------------------------------

local function log(message)
    local line = '[BreederMoneyMechanic] ' .. tostring(message)
    print(line)
    if isSampAvailable() then
        sampAddChatMessage('{65D6FF}[Breeder]{FFFFFF} ' .. tostring(message), -1)
    end
end

local function saveConfig()
    if okInicfg then
        local ok, err = pcall(inicfg.save, cfg, 'BreederMoneyMechanic')
        if not ok then
            runtime.lastError = tostring(err)
            log('Gagal menyimpan INI: ' .. tostring(err))
        end
    end
end

local function setState(nextState, message)
    runtime.state = nextState
    runtime.stateSince = os.clock()
    runtime.status = message or nextState
    log(runtime.status)
end

local function stripSampColors(text)
    return tostring(text or ''):gsub('{%x%x%x%x%x%x}', '')
end

local function containsPlain(haystack, needle)
    haystack, needle = tostring(haystack or ''), tostring(needle or '')
    if needle == '' then return false end
    return haystack:lower():find(needle:lower(), 1, true) ~= nil
end

local function getPosition()
    if not isCharInAnyCar(PLAYER_PED) and doesCharExist(PLAYER_PED) then
        local x, y, z = getCharCoordinates(PLAYER_PED)
        return tonumber(x), tonumber(y), tonumber(z)
    end
    return nil, nil, nil
end

local function distanceTo(x, y, z)
    local px, py, pz = getPosition()
    if not px then return nil end
    local dx, dy, dz = x - px, y - py, z - pz
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local function formatCoordinate(isSet, x, y, z)
    if not isSet then return 'Not set' end
    return string.format('%.2f, %.2f, %.2f', x, y, z)
end

local stopNavigation, startNavigation, failCycle, queueKey

------------------------------------------------------------------------
-- Input tombol (Y / N)
------------------------------------------------------------------------

local function releaseKeys()
    if type(setVirtualKeyDown) == 'function' then
        pcall(setVirtualKeyDown, VK_Y, false)
        pcall(setVirtualKeyDown, VK_N, false)
    end
end

local function canSendInput()
    if not isSampAvailable() then return false, 'SA-MP belum tersedia' end
    if not doesCharExist(PLAYER_PED) then return false, 'karakter belum ada' end
    if isCharInAnyCar(PLAYER_PED) then return false, 'karakter di kendaraan' end
    if type(sampIsChatInputActive) == 'function' and sampIsChatInputActive() then
        return false, 'input chat sedang aktif'
    end
    if type(sampIsDialogActive) == 'function' and sampIsDialogActive() then
        return false, 'dialog sedang terbuka'
    end
    return true
end

local function sendKeyNow(which)
    local vk = (which == 'Y') and VK_Y or VK_N
    if type(setVirtualKeyDown) ~= 'function' then return false, 'setVirtualKeyDown tidak tersedia' end
    if type(lua_thread) ~= 'table' or type(lua_thread.create) ~= 'function' then
        return false, 'lua_thread tidak tersedia'
    end
    if runtime.keyBusy then return false, 'tombol sebelumnya masih ditahan' end
    local ok, why = canSendInput()
    if not ok then return false, why end

    runtime.keyBusy = true
    lua_thread.create(function()
        local okp, err = pcall(function()
            setVirtualKeyDown(vk, true)
            wait(tonumber(cfg.general.key_hold_ms) or 90)
        end)
        pcall(setVirtualKeyDown, vk, false)
        runtime.keyBusy = false
        if not okp then log('Gagal menekan ' .. which .. ': ' .. tostring(err)) end
    end)
    log('Tombol ' .. which .. ' dikirim.')
    return true
end

queueKey = function(which, delay)
    local now = os.clock()
    runtime.cycle.pendingKey = { which = which, due = now + (delay or 0.4), since = now }
end

------------------------------------------------------------------------
-- Kontrol umum
------------------------------------------------------------------------

failCycle = function(message)
    stopNavigation()
    releaseKeys()
    cfg.general.enabled = false
    runtime.cycle = newCycle()
    runtime.maritimPending = false
    runtime.lastError = tostring(message)
    setState(STATE.ERROR, 'ERROR: ' .. tostring(message) .. ' Automation dihentikan.')
    saveConfig()
end

local function emergencyStop(reason)
    cfg.general.enabled = false
    stopNavigation()
    releaseKeys()
    runtime.cycle = newCycle()
    runtime.maritimPending = false
    runtime.emergency = true
    setState(STATE.STOPPED, 'EMERGENCY STOP: ' .. tostring(reason or 'Manual stop'))
    saveConfig()
end

local function setCoordinate(which)
    local x, y, z = getPosition()
    if not x or not y or not z then
        log('Tidak bisa membaca posisi karakter. Pastikan karakter sedang berjalan.')
        return
    end

    if which == 'job' then
        cfg.coordinates.job_set = true
        cfg.coordinates.job_x, cfg.coordinates.job_y, cfg.coordinates.job_z = x, y, z
        log(string.format('CP Job disimpan: %.3f, %.3f, %.3f', x, y, z))
    elseif which == 'afk' then
        cfg.coordinates.afk_set = true
        cfg.coordinates.afk_x, cfg.coordinates.afk_y, cfg.coordinates.afk_z = x, y, z
        log(string.format('CP AFK disimpan: %.3f, %.3f, %.3f', x, y, z))
    end
    saveConfig()
end

------------------------------------------------------------------------
-- Navigasi: task GTA + recovery bertingkat + detour A*
------------------------------------------------------------------------

stopNavigation = function()
    local nav = runtime.navigation
    if nav.active and not nav.manual then
        pcall(clearCharTasksImmediately, PLAYER_PED)
    end
    nav.active = false
    nav.target = nil
    nav.purpose = nil
    nav.route = nil
    nav.planning = false
    nav.id = nav.id + 1 -- membatalkan planner yang masih berjalan
end

local function issueMove(x, y, z, usePathNodes)
    local ok, err
    if usePathNodes and type(taskFollowPathNodesToCoord) == 'function' then
        ok, err = pcall(taskFollowPathNodesToCoord, PLAYER_PED, x, y, z, 4, 20000)
    else
        ok, err = pcall(taskGoToCoordAnyMeans, PLAYER_PED, x, y, z, 4, -1)
    end
    return ok, err
end

local function arrivalRadius(nav)
    if nav.purpose == 'checkpoint' then
        local r = tonumber(runtime.checkpoint.radius) or 0
        if r <= 0 then return 2.0 end
        return math.max(1.2, math.min(r * 0.8, 4.0))
    end
    return 2.5
end

-- Perencana rute alternatif: A* pada grid 2 m (radius 40 m) dengan
-- processLineOfSight sebagai uji halangan. Berjalan di lua_thread dan
-- menyerahkan kendali tiap 30 ray agar FPS tidak turun. Asumsi: medan datar
-- pada ketinggian karakter saat mulai (lihat README, bagian keterbatasan).
local function planDetour(myId, sx, sy, sz, gx, gy, onDone)
    if type(lua_thread) ~= 'table' or type(lua_thread.create) ~= 'function' then
        onDone(nil, 'lua_thread tidak tersedia'); return
    end
    if type(processLineOfSight) ~= 'function' then
        onDone(nil, 'processLineOfSight tidak tersedia'); return
    end

    local nav = runtime.navigation
    local step, R = 2.0, 20
    local W = 2 * R + 1

    local function computeRoute()
        local function key(i, j) return (i + R) * W + (j + R) end
        local function clamp(v, lo, hi) if v < lo then return lo elseif v > hi then return hi end return v end
        local function round(v) return math.floor(v + 0.5) end

        -- Posisi target nyata dalam satuan sel. Bila di luar grid, rute dibuat
        -- ke sel yang paling dekat dengan target (bukan ke titik yang dijepit).
        local rgi, rgj = (gx - sx) / step, (gy - sy) / step
        local inside = math.abs(rgi) <= R and math.abs(rgj) <= R
        local gi = clamp(round(rgi), -R, R)
        local gj = clamp(round(rgj), -R, R)
        local function hdist(i, j) return math.sqrt((rgi - i) ^ 2 + (rgj - j) ^ 2) end

        local calls, cancelled, planErr = 0, false, nil
        local function blocked(i1, j1, i2, j2)
            calls = calls + 1
            if calls % 30 == 0 then
                wait(0)
                if nav.id ~= myId or not nav.active then cancelled = true; return true end
            end
            local ok, hit = pcall(processLineOfSight,
                sx + i1 * step, sy + j1 * step, sz,
                sx + i2 * step, sy + j2 * step, sz,
                true, true, false, true)
            if not ok then planErr = tostring(hit); cancelled = true; return true end
            return hit == true
        end

        local g, parent, cell, closed = {}, {}, {}, {}
        local startK = key(0, 0)
        g[startK] = 0
        cell[startK] = { 0, 0 }
        local open = { { 0, 0, hdist(0, 0) } }
        local dirs = { {1,0}, {-1,0}, {0,1}, {0,-1}, {1,1}, {1,-1}, {-1,1}, {-1,-1} }
        local expansions, found = 0, false
        local bestK, bestH = startK, hdist(0, 0)

        while #open > 0 and not cancelled do
            local bi, bf = 1, open[1][3]
            for n = 2, #open do
                if open[n][3] < bf then bi, bf = n, open[n][3] end
            end
            local cur = open[bi]
            open[bi] = open[#open]
            open[#open] = nil

            local ci, cj = cur[1], cur[2]
            local ck = key(ci, cj)
            if not closed[ck] then
                closed[ck] = true
                local ch = hdist(ci, cj)
                if ch < bestH - 1e-6 then bestK, bestH = ck, ch end
                if inside and ci == gi and cj == gj then found = true; break end
                expansions = expansions + 1
                if expansions > 1500 then break end
                for _, d in ipairs(dirs) do
                    local ni, nj = ci + d[1], cj + d[2]
                    if math.abs(ni) <= R and math.abs(nj) <= R then
                        local nk = key(ni, nj)
                        if not closed[nk] then
                            local cost = g[ck] + ((d[1] ~= 0 and d[2] ~= 0) and 1.4142 or 1)
                            if g[nk] == nil or cost < g[nk] then
                                if not blocked(ci, cj, ni, nj) then
                                    g[nk] = cost
                                    parent[nk] = ck
                                    cell[nk] = { ni, nj }
                                    open[#open + 1] = { ni, nj, cost + hdist(ni, nj) }
                                elseif cancelled then
                                    break
                                end
                            end
                        end
                    end
                end
            end
        end

        if cancelled then return nil, planErr or 'dibatalkan' end
        local endK = found and key(gi, gj) or bestK
        if not found and (endK == startK or hdist(0, 0) - bestH < 1.0) then
            return nil, 'tidak ada kemajuan menuju target dalam radius 40 m'
        end

        local path = {}
        local k = endK
        while k do
            path[#path + 1] = cell[k]
            k = parent[k]
        end
        local rev = {}
        for n = #path, 1, -1 do rev[#rev + 1] = path[n] end

        local route = {}
        for n = 2, #rev do
            local prev, cur, nxt = rev[n - 1], rev[n], rev[n + 1]
            local keep = true
            if nxt then
                if cur[1] - prev[1] == nxt[1] - cur[1] and cur[2] - prev[2] == nxt[2] - cur[2] then
                    keep = false -- titik di tengah garis lurus tidak perlu
                end
            end
            if keep then route[#route + 1] = { x = sx + cur[1] * step, y = sy + cur[2] * step, z = sz } end
        end
        return route
    end

    lua_thread.create(function()
        local ok, route, err = pcall(computeRoute)
        if not ok then onDone(nil, tostring(route)) else onDone(route, err) end
    end)
end

local function startDetourPlan(sx, sy, sz)
    local nav = runtime.navigation
    local myId = nav.id
    local t = nav.target
    nav.planning = true
    nav.route = nil
    runtime.status = 'Macet: menghitung rute alternatif (A*)...'
    log(runtime.status)
    pcall(clearCharTasksImmediately, PLAYER_PED)

    planDetour(myId, sx, sy, sz, t.x, t.y, function(route, err)
        if nav.id ~= myId or not nav.active then return end
        nav.planning = false
        if not route then
            failCycle('Tidak ada jalur alternatif: ' .. tostring(err))
            return
        end
        nav.lastProgressAt = os.clock()
        if #route == 0 then
            issueMove(t.x, t.y, t.z)
            return
        end
        nav.route = route
        nav.routeIdx = 1
        runtime.status = string.format('Rute alternatif: %d waypoint.', #route)
        log(runtime.status)
        issueMove(route[1].x, route[1].y, route[1].z)
    end)
end

local function recoverNavigation(x, y, z)
    local nav = runtime.navigation
    local t = nav.target
    nav.stage = nav.stage + 1
    nav.lastProgressAt = os.clock()
    nav.lastX, nav.lastY, nav.lastZ = x, y, z

    if nav.stage == 1 then
        runtime.status = 'Macet: mengirim ulang task jalan.'
        log(runtime.status)
        local wp = nav.route and nav.route[nav.routeIdx]
        if wp then issueMove(wp.x, wp.y, wp.z) else issueMove(t.x, t.y, t.z) end
    elseif nav.stage == 2 and cfg.general.use_path_nodes
        and type(taskFollowPathNodesToCoord) == 'function' then
        runtime.status = 'Macet: mencoba rute path-node ped GTA.'
        log(runtime.status)
        nav.route = nil
        issueMove(t.x, t.y, t.z, true)
    elseif cfg.general.auto_detour and nav.detours < 2 then
        nav.detours = nav.detours + 1
        startDetourPlan(x, y, z)
    else
        failCycle('Navigasi macet dan recovery habis (kirim ulang, path-node, detour).')
    end
end

local onArrive

local function navigationTick()
    local nav = runtime.navigation
    if not nav.active or not nav.target then return end
    if not cfg.general.enabled or runtime.emergency then
        stopNavigation()
        return
    end
    if isCharInAnyCar(PLAYER_PED) then
        failCycle('Navigasi dihentikan karena karakter masuk kendaraan.')
        return
    end
    local x, y, z = getPosition()
    if not x then return end
    local now = os.clock()
    local t = nav.target

    local dx, dy, dz = t.x - x, t.y - y, t.z - z
    local d2 = math.sqrt(dx * dx + dy * dy)
    if d2 <= arrivalRadius(nav) and math.abs(dz) <= 6 then
        local purpose = nav.purpose
        stopNavigation()
        onArrive(purpose)
        return
    end

    if now - nav.startedAt >= TIMEOUT.NAV_TOTAL then
        failCycle('Navigasi timeout ' .. TIMEOUT.NAV_TOTAL .. ' detik.')
        return
    end
    if nav.manual or nav.planning then return end

    -- Mengikuti waypoint rute alternatif.
    if nav.route then
        local wp = nav.route[nav.routeIdx]
        if wp then
            local wd = math.sqrt((wp.x - x) ^ 2 + (wp.y - y) ^ 2)
            if wd <= 1.6 then
                nav.routeIdx = nav.routeIdx + 1
                local nxt = nav.route[nav.routeIdx]
                if nxt then
                    issueMove(nxt.x, nxt.y, nxt.z)
                else
                    nav.route = nil
                    issueMove(t.x, t.y, t.z)
                end
                nav.lastProgressAt = now
                nav.lastX, nav.lastY, nav.lastZ = x, y, z
                return
            end
        end
    end

    local moved = 0
    if nav.lastX then
        local mx, my, mz = x - nav.lastX, y - nav.lastY, z - nav.lastZ
        moved = math.sqrt(mx * mx + my * my + mz * mz)
    end
    if moved >= 0.75 then
        nav.lastProgressAt = now
        nav.lastX, nav.lastY, nav.lastZ = x, y, z
    elseif now - nav.lastProgressAt >= TIMEOUT.NAV_STUCK then
        recoverNavigation(x, y, z)
    end
end

startNavigation = function(x, y, z, purpose)
    local nav = runtime.navigation
    if isCharInAnyCar(PLAYER_PED) then
        failCycle('Navigasi dibatalkan: keluar dari kendaraan terlebih dahulu.')
        return false
    end
    stopNavigation()
    nav.manual = not cfg.general.auto_walk
    if not nav.manual then
        local ok, err = issueMove(x, y, z)
        if not ok then
            failCycle('Gagal memulai navigasi: ' .. tostring(err))
            return false
        end
    end
    local px, py, pz = getPosition()
    local now = os.clock()
    nav.active = true
    nav.target = { x = x, y = y, z = z }
    nav.purpose = purpose
    nav.lastX, nav.lastY, nav.lastZ = px, py, pz
    nav.lastProgressAt = now
    nav.startedAt = now
    nav.stage = 0
    nav.detours = 0
    nav.planning = false
    nav.route = nil
    nav.routeIdx = 1

    local suffix = nav.manual and ' (Auto Walk OFF: jalan manual, arah dipantau.)' or ''
    if purpose == 'job' then
        setState(STATE.MOVING_TO_JOB, 'Menuju CP Job.' .. suffix)
    elseif purpose == 'checkpoint' then
        setState(STATE.MOVING_TO_CHECKPOINT, 'Menuju checkpoint server.' .. suffix)
    elseif purpose == 'afk' then
        setState(STATE.RETURNING_TO_AFK, 'Kembali ke koordinat AFK.' .. suffix)
    end
    return true
end

------------------------------------------------------------------------
-- Siklus pekerjaan
------------------------------------------------------------------------

local function beginCycle()
    if runtime.cycle.active then return false end
    runtime.cycle = newCycle()
    runtime.cycle.active = true
    return startNavigation(cfg.coordinates.job_x, cfg.coordinates.job_y, cfg.coordinates.job_z, 'job')
end

local function enterWaiting(message)
    runtime.cycle = newCycle()
    setState(STATE.WAITING_FOR_WORK, message)
    if runtime.maritimPending and cfg.general.enabled then
        runtime.maritimPending = false
        beginCycle()
    end
end

onArrive = function(purpose)
    local cy = runtime.cycle
    if purpose == 'job' then
        cy.yAttempts = 0
        cy.keySentAt = nil
        if cfg.general.auto_keys then
            setState(STATE.ACTIVATING_JOB, 'Tiba di CP Job. Menekan Y.')
            queueKey('Y', 0.5)
        else
            setState(STATE.ACTIVATING_JOB, 'Tiba di CP Job. Tekan Y secara manual.')
        end
    elseif purpose == 'checkpoint' then
        cy.arrivedCp = { x = runtime.checkpoint.x, y = runtime.checkpoint.y }
        if cfg.general.auto_keys then
            setState(STATE.COMPLETING_TASK, 'Tiba di checkpoint. Menekan N satu kali.')
            queueKey('N', 0.4)
        else
            setState(STATE.DETECTING_COMPLETION, 'Tiba di checkpoint. Tekan N secara manual.')
        end
    elseif purpose == 'afk' then
        enterWaiting('Tiba di koordinat AFK. Menunggu pesan MARITIM berikutnya.')
    end
end

local function cycleTick()
    if not cfg.general.enabled or runtime.emergency then return end
    local cy = runtime.cycle
    if not cy.active then return end
    local now = os.clock()
    local st = runtime.state

    -- Antrean tombol: kirim hanya jika kondisi game aman.
    local pk = cy.pendingKey
    if pk and now >= pk.due then
        local ok, why = sendKeyNow(pk.which)
        if ok then
            cy.pendingKey = nil
            if pk.which == 'Y' then
                cy.yAttempts = cy.yAttempts + 1
                cy.keySentAt = now
                runtime.status = 'Y dikirim. Menunggu dialog level.'
            else
                setState(STATE.DETECTING_COMPLETION, 'N dikirim. Menunggu respons server.')
            end
        elseif now - pk.since > TIMEOUT.KEY_SEND_WAIT then
            failCycle('Tidak bisa mengirim ' .. pk.which .. ': ' .. tostring(why))
            return
        else
            pk.due = now + 0.5
        end
        return
    end

    if st == STATE.ACTIVATING_JOB then
        if cfg.general.auto_keys then
            if not cy.pendingKey and cy.keySentAt and now - cy.keySentAt > TIMEOUT.KEY_CONFIRM then
                if cy.yAttempts < TIMEOUT.Y_MAX_ATTEMPTS then
                    cy.keySentAt = nil
                    queueKey('Y', 0.2)
                else
                    failCycle('Dialog level tidak muncul setelah ' .. cy.yAttempts .. 'x Y.')
                end
            end
        elseif now - runtime.stateSince > TIMEOUT.ACTIVATE_MANUAL then
            failCycle('Y tidak ditekan dalam ' .. TIMEOUT.ACTIVATE_MANUAL .. ' detik.')
        end
    elseif st == STATE.READING_LEVEL_DIALOG or st == STATE.SELECTING_LEVEL then
        if cy.levelDone then
            if now - cy.levelDoneAt > TIMEOUT.CHECKPOINT_AFTER_LEVEL then
                failCycle('Checkpoint tidak muncul setelah level dipilih.')
            end
        else
            local limit = cfg.general.auto_select_level and TIMEOUT.LEVEL_DIALOG or TIMEOUT.LEVEL_MANUAL
            if not runtime.dialogAutoPending and now - runtime.stateSince > limit then
                failCycle('Pemilihan level tidak selesai dalam ' .. limit .. ' detik.')
            end
        end
    elseif st == STATE.DETECTING_COMPLETION then
        local limit = cfg.general.auto_keys and TIMEOUT.AFTER_N or TIMEOUT.AFTER_N_MANUAL
        if now - runtime.stateSince > limit then
            failCycle('Tidak ada respons server dalam ' .. limit .. ' detik setelah N.')
        end
    end
end

------------------------------------------------------------------------
-- Kontrol dari panel
------------------------------------------------------------------------

local function startAutomation()
    if runtime.emergency then
        log('Emergency Stop aktif. Tekan Reset Emergency sebelum Start.')
        return
    end
    if not cfg.coordinates.job_set then
        log('Set CP Job terlebih dahulu.')
        return
    end
    if not cfg.coordinates.afk_set then
        log('Set CP AFK terlebih dahulu.')
        return
    end
    cfg.general.enabled = true
    runtime.cycle = newCycle()
    runtime.maritimPending = false
    setState(STATE.WAITING_FOR_WORK, 'Waiting for MARITIM work-available message.')
    saveConfig()
end

local function stopAutomation()
    cfg.general.enabled = false
    stopNavigation()
    releaseKeys()
    runtime.cycle = newCycle()
    runtime.maritimPending = false
    setState(STATE.STOPPED, 'Automation stopped manually.')
    saveConfig()
end

local function resetEmergency()
    runtime.emergency = false
    stopNavigation()
    releaseKeys()
    cfg.general.enabled = false
    runtime.cycle = newCycle()
    setState(STATE.IDLE, 'Emergency reset. Automation remains disabled.')
    saveConfig()
end

------------------------------------------------------------------------
-- Chat
------------------------------------------------------------------------

local function handleChatMessage(message)
    local clean = (stripSampColors(message))
    runtime.lastChat = clean
    local cy = runtime.cycle

    if containsPlain(clean, cfg.general.maritim_pattern) then
        runtime.lastMaritimAt = os.clock()
        if cfg.general.enabled and not runtime.emergency then
            if runtime.state == STATE.WAITING_FOR_WORK and not cy.active then
                beginCycle()
            elseif cy.active then
                runtime.maritimPending = true -- dijalankan setelah siklus sekarang selesai
            end
        end
    end

    local completionPattern = tostring(cfg.general.completion_pattern or '')
    if completionPattern ~= '' and containsPlain(clean, completionPattern) then
        local now = os.clock()
        if now - runtime.lastCompletionAt > 2 then
            runtime.lastCompletionAt = now
            cfg.stats.completed = (tonumber(cfg.stats.completed) or 0) + 1
            saveConfig()
            if cfg.general.enabled and cy.active then
                stopNavigation()
                cy.pendingKey = nil
                if cfg.general.auto_return_afk and cfg.coordinates.afk_set then
                    startNavigation(cfg.coordinates.afk_x, cfg.coordinates.afk_y, cfg.coordinates.afk_z, 'afk')
                else
                    enterWaiting('Job selesai. Auto Return AFK tidak aktif; kembali manual ke area AFK.')
                end
            end
        end
    end
end

------------------------------------------------------------------------
-- Dialog level
------------------------------------------------------------------------

local function parseLevelRows(dialogText)
    local rows = {}
    local targetLevel = tonumber(cfg.general.target_level) or 1
    local rowIndex = 0
    local normalized = tostring(dialogText or ''):gsub('\r\n', '\n'):gsub('\r', '\n')

    normalized = normalized:gsub('\n$', '')
    for rawLine in (normalized .. '\n'):gmatch('(.-)\n') do
        local line = stripSampColors(rawLine)
        line = line:gsub('^%s+', '')
        line = line:gsub('%s+$', '')
        local lower = line:lower()
        local foundLevel = lower:match('%f[%a]level%s*(%d+)')
            or lower:match('%f[%a]lvl%.?%s*(%d+)')
        local levelNumber = tonumber(foundLevel)
        rows[#rows + 1] = {
            index = rowIndex,
            text = line,
            level = levelNumber,
            isTarget = levelNumber == targetLevel
        }
        rowIndex = rowIndex + 1
    end

    local targetRow = nil
    for _, row in ipairs(rows) do
        if row.isTarget then
            if targetRow ~= nil then
                return rows, nil, false, 'Nama level target muncul lebih dari sekali.'
            end
            targetRow = row.index
        end
    end

    if targetRow == nil then
        return rows, nil, false, 'Level ' .. tostring(targetLevel) .. ' tidak ditemukan pada dialog.'
    end
    return rows, targetRow, true, 'Target level ditemukan pada indeks ' .. tostring(targetRow) .. '.'
end

local function markLevelDone(note)
    local cy = runtime.cycle
    cy.levelDone = true
    cy.levelDoneAt = os.clock()
    setState(STATE.SELECTING_LEVEL, note or ('Level ' .. tostring(cfg.general.target_level) ..
        ' terpilih. Menunggu checkpoint server.'))
end

local function autoSelectDialogRow(dialogId, targetRow)
    if not cfg.general.enabled or not cfg.general.auto_select_level then return end
    if type(lua_thread) ~= 'table' or type(lua_thread.create) ~= 'function' then
        failCycle('Auto select gagal: lua_thread tidak tersedia.')
        return
    end

    runtime.dialogAutoPending = true
    runtime.dialogAutoAttempted = true
    setState(STATE.SELECTING_LEVEL, 'Menyiapkan highlight pada level target...')

    lua_thread.create(function()
        wait(300)
        local ok, err = pcall(function()
            if type(sampIsDialogActive) ~= 'function'
                or type(sampGetCurrentDialogId) ~= 'function'
                or type(sampGetListboxItemsCount) ~= 'function'
                or type(sampSetCurrentDialogListItem) ~= 'function'
                or type(sampGetCurrentDialogListItem) ~= 'function'
                or type(sampCloseCurrentDialogWithButton) ~= 'function' then
                error('API dialog SAMPFUNCS/MoonLoader tidak lengkap.')
            end
            if not sampIsDialogActive() or tonumber(sampGetCurrentDialogId()) ~= tonumber(dialogId) then
                error('Popup sudah tertutup atau dialog ID berubah.')
            end
            local count = tonumber(sampGetListboxItemsCount()) or 0
            if targetRow < 0 or targetRow >= count then
                error(string.format('Indeks target %d di luar jumlah baris dialog (%d).', targetRow, count))
            end

            sampSetCurrentDialogListItem(targetRow)
            wait(250)
            if not sampIsDialogActive() or tonumber(sampGetCurrentDialogId()) ~= tonumber(dialogId) then
                error('Dialog berubah sebelum highlight bisa diverifikasi.')
            end
            local selected = tonumber(sampGetCurrentDialogListItem())
            if selected ~= targetRow then
                error(string.format('Highlight tidak cocok. Target %d, terbaca %s.', targetRow, tostring(selected)))
            end

            runtime.dialogSelectionIndex = selected
            runtime.status = 'Highlight level ' .. tostring(cfg.general.target_level) .. ' terpasang. Mengonfirmasi pilihan...'
            -- 1 = tombol kiri (Select/konfirmasi), 0 = tombol kanan (Close/batal)
            sampCloseCurrentDialogWithButton(1)

            -- Cadangan bila hook respons tidak terpanggil oleh penutupan dialog.
            wait(600)
            local cy = runtime.cycle
            if cy.active and not cy.levelDone and not sampIsDialogActive() then
                runtime.dialogSelectionVerified = true
                markLevelDone()
            end
        end)
        runtime.dialogAutoPending = false
        if not ok then
            runtime.dialogSelectionVerified = false
            failCycle('Auto select dibatalkan: ' .. tostring(err))
        end
    end)
end

local function handleDialogShown(dialogId, dialogType, title, button1, button2, text)
    runtime.lastDialog = {
        id = tonumber(dialogId),
        style = tonumber(dialogType),
        title = tostring(title or ''),
        button1 = tostring(button1 or ''),
        button2 = tostring(button2 or ''),
        text = tostring(text or '')
    }
    runtime.dialogSelectionVerified = false
    runtime.dialogSelectionIndex = nil
    runtime.dialogAutoPending = false
    runtime.dialogAutoAttempted = false
    runtime.dialogTargetRow = nil
    runtime.parsedDialogRows = {}

    local cy = runtime.cycle
    local levelContext = cfg.general.enabled and cy.active and runtime.state == STATE.ACTIVATING_JOB

    if tonumber(dialogType) ~= 2 and tonumber(dialogType) ~= 4 then
        runtime.dialogRecognized = false
        runtime.status = 'Dialog bukan list/tablist. Pemilihan level dibatalkan.'
        if levelContext then failCycle('Dialog setelah Y bukan list level (tipe ' .. tostring(dialogType) .. ').') end
        return
    end

    local rows, targetRow, ok, message = parseLevelRows(text)
    runtime.parsedDialogRows = rows
    runtime.dialogTargetRow = targetRow
    runtime.dialogRecognized = ok

    if ok then
        runtime.status = message
        if levelContext then
            setState(STATE.READING_LEVEL_DIALOG, message)
            if cfg.general.auto_select_level then
                autoSelectDialogRow(dialogId, targetRow)
            else
                runtime.status = message .. ' Pilih level secara manual.'
            end
        end
    else
        runtime.status = 'Dialog level tidak valid: ' .. message
        log(runtime.status)
        if levelContext then failCycle('Dialog level tidak valid: ' .. message) end
    end
end

local function handleDialogResponse(dialogId, button, listboxId, input)
    if not runtime.lastDialog or tonumber(dialogId) ~= runtime.lastDialog.id then return end
    local chosen = tonumber(listboxId)
    runtime.dialogSelectionIndex = chosen
    runtime.dialogSelectionVerified = runtime.dialogRecognized
        and runtime.dialogTargetRow ~= nil
        and chosen == runtime.dialogTargetRow

    local cy = runtime.cycle
    local inLevelFlow = cfg.general.enabled and cy.active and not cy.levelDone
        and (runtime.state == STATE.READING_LEVEL_DIALOG or runtime.state == STATE.SELECTING_LEVEL)

    if runtime.dialogSelectionVerified and tonumber(button) == 1 then
        runtime.status = 'Berhasil memilih Level ' .. tostring(cfg.general.target_level) ..
            ' pada indeks ' .. tostring(chosen) .. '. Respons dialog sudah cocok.'
        if inLevelFlow then markLevelDone() end
    else
        runtime.status = 'Respons dialog tidak cocok dengan level target. Periksa format dialog server.'
        log(runtime.status)
        if inLevelFlow then
            failCycle(string.format('Respons dialog tidak sesuai (tombol %s, indeks %s).',
                tostring(button), tostring(chosen)))
        end
    end
end

------------------------------------------------------------------------
-- Checkpoint
------------------------------------------------------------------------

local function handleCheckpoint(x, y, z, radius)
    runtime.cpEpoch = runtime.cpEpoch + 1
    local cp = runtime.checkpoint
    cp.active = true
    cp.x = tonumber(x) or 0.0
    cp.y = tonumber(y) or 0.0
    cp.z = tonumber(z) or 0.0
    cp.radius = tonumber(radius) or 0.0
    runtime.status = string.format('Checkpoint received: %.2f, %.2f, %.2f', cp.x, cp.y, cp.z)

    local cy = runtime.cycle
    if not (cfg.general.enabled and cy.active) then return end
    local st = runtime.state

    if st == STATE.READING_LEVEL_DIALOG or st == STATE.SELECTING_LEVEL then
        if not cy.levelDone then
            -- Highlight sudah terverifikasi dan dialog sudah tertutup, lalu server
            -- mengirim checkpoint: itu konfirmasi bahwa level terpilih.
            local closed = type(sampIsDialogActive) == 'function' and not sampIsDialogActive()
            if runtime.dialogSelectionIndex ~= nil and runtime.dialogSelectionIndex == runtime.dialogTargetRow
                and closed then
                markLevelDone()
            else
                return
            end
        end
    elseif st == STATE.DETECTING_COMPLETION then
        local a = cy.arrivedCp
        if a and math.sqrt((a.x - cp.x) ^ 2 + (a.y - cp.y) ^ 2) <= 1.0 then
            return -- checkpoint yang sama dikirim ulang oleh server
        end
    elseif st == STATE.MOVING_TO_CHECKPOINT then
        local nav = runtime.navigation
        local t = nav.target
        if nav.active and t and math.sqrt((t.x - cp.x) ^ 2 + (t.y - cp.y) ^ 2) <= 0.5 then
            return
        end
    else
        return
    end
    cy.pendingKey = nil
    startNavigation(cp.x, cp.y, cp.z, 'checkpoint')
end

local function handleCheckpointDisabled()
    runtime.cpEpoch = runtime.cpEpoch + 1
    runtime.checkpoint.active = false
    runtime.status = 'Checkpoint disabled by server.'
    local cy = runtime.cycle
    if cfg.general.enabled and cy.active and runtime.state == STATE.MOVING_TO_CHECKPOINT then
        stopNavigation()
        cy.arrivedCp = nil
        setState(STATE.DETECTING_COMPLETION, 'Checkpoint hilang. Menunggu checkpoint baru atau pesan selesai.')
    end
end

------------------------------------------------------------------------
-- ImGui
------------------------------------------------------------------------

local function setupImgui()
    if not okImgui then return end

    local visible = imgui.new.bool(true)
    local level = imgui.new.int(math.max(0, math.min(4, (tonumber(cfg.general.target_level) or 1) - 1)))
    local completion = imgui.new.char[256]()
    local ffi = require 'ffi'
    ffi.copy(completion, tostring(cfg.general.completion_pattern or ''))

    local levels = { 'Level 1', 'Level 2', 'Level 3', 'Level 4', 'Level 5' }
    -- imgui.Combo butuh array C (const char*[]), bukan tabel Lua biasa.
    local levelItems = imgui.new['const char*'][#levels](levels)

    -- Style harus diatur saat inisialisasi mimgui, bukan saat script dimuat.
    imgui.OnInitialize(function()
        pcall(function()
            local style = imgui.GetStyle()
            style.WindowRounding = 8
            style.FrameRounding = 5
            style.GrabRounding = 5
            style.WindowPadding = imgui.ImVec2(13, 12)
            style.FramePadding = imgui.ImVec2(8, 6)
            style.ItemSpacing = imgui.ImVec2(8, 7)
            style.Colors[imgui.Col.WindowBg] = imgui.ImVec4(0.035, 0.065, 0.085, 0.98)
            style.Colors[imgui.Col.TitleBg] = imgui.ImVec4(0.025, 0.045, 0.060, 1.0)
            style.Colors[imgui.Col.TitleBgActive] = imgui.ImVec4(0.045, 0.105, 0.135, 1.0)
            style.Colors[imgui.Col.FrameBg] = imgui.ImVec4(0.075, 0.115, 0.140, 1.0)
            style.Colors[imgui.Col.Button] = imgui.ImVec4(0.055, 0.245, 0.310, 1.0)
            style.Colors[imgui.Col.ButtonHovered] = imgui.ImVec4(0.075, 0.355, 0.430, 1.0)
        end)
    end)

    local function cfgCheckbox(label, key)
        local b = imgui.new.bool(cfg.general[key] == true)
        if imgui.Checkbox(label, b) then
            cfg.general[key] = b[0]
            saveConfig()
            return true
        end
        return false
    end

    imgui.OnFrame(
        function() return runtime.showWindow end,
        function()
            imgui.SetNextWindowSize(imgui.ImVec2(470, 640), imgui.Cond.FirstUseEver)
            imgui.Begin('Breeder Money Mechanic | autojb', visible)

            imgui.TextColored(imgui.ImVec4(0.38, 0.82, 1.0, 1.0),
                'SA-MP 0.3.7 R1  |  v0.5 full-auto')
            imgui.Separator()

            imgui.Text('AUTOMATION')
            if imgui.Button('START', imgui.ImVec2(145, 30)) then startAutomation() end
            imgui.SameLine()
            if imgui.Button('STOP', imgui.ImVec2(145, 30)) then stopAutomation() end
            imgui.SameLine()
            if imgui.Button('EMERGENCY STOP', imgui.ImVec2(145, 30)) then
                emergencyStop('Button pressed')
            end

            imgui.Text('State: ' .. tostring(runtime.state))
            imgui.TextWrapped('Status: ' .. tostring(runtime.status))
            imgui.Separator()

            imgui.Text('COORDINATES')
            if imgui.Button('Set CP Job', imgui.ImVec2(145, 28)) then setCoordinate('job') end
            imgui.SameLine()
            imgui.TextWrapped(formatCoordinate(cfg.coordinates.job_set,
                cfg.coordinates.job_x, cfg.coordinates.job_y, cfg.coordinates.job_z))

            if imgui.Button('Set CP AFK', imgui.ImVec2(145, 28)) then setCoordinate('afk') end
            imgui.SameLine()
            imgui.TextWrapped(formatCoordinate(cfg.coordinates.afk_set,
                cfg.coordinates.afk_x, cfg.coordinates.afk_y, cfg.coordinates.afk_z))

            imgui.Separator()
            imgui.Text('JOB SETTINGS')
            if cfgCheckbox('Auto Walk (native GTA route)', 'auto_walk') then
                local nav = runtime.navigation
                if not cfg.general.auto_walk and nav.active and not nav.manual then
                    pcall(clearCharTasksImmediately, PLAYER_PED)
                    nav.manual = true
                    nav.route = nil
                    nav.planning = false
                end
            end
            cfgCheckbox('Auto Return AFK after completion', 'auto_return_afk')
            cfgCheckbox('Auto Select Target Level', 'auto_select_level')
            cfgCheckbox('Auto press Y / N', 'auto_keys')
            cfgCheckbox('Recovery: path-node ped GTA', 'use_path_nodes')
            cfgCheckbox('Recovery: rute alternatif A*', 'auto_detour')
            if imgui.Combo('Target level', level, levelItems, #levels) then
                cfg.general.target_level = level[0] + 1
                runtime.dialogTargetRow = nil
                runtime.dialogSelectionVerified = false
                saveConfig()
            end

            if imgui.Button('Tes tekan Y', imgui.ImVec2(145, 26)) then
                local ok, why = sendKeyNow('Y')
                if not ok then log('Tes Y gagal: ' .. tostring(why)) end
            end
            imgui.SameLine()
            if imgui.Button('Tes tekan N', imgui.ImVec2(145, 26)) then
                local ok, why = sendKeyNow('N')
                if not ok then log('Tes N gagal: ' .. tostring(why)) end
            end

            local cp = runtime.checkpoint
            if cp.active then
                imgui.Text(string.format('Active CP: %.2f, %.2f, %.2f', cp.x, cp.y, cp.z))
                imgui.Text(string.format('CP radius: %.2f', cp.radius))
                local d = distanceTo(cp.x, cp.y, cp.z)
                imgui.Text('Distance: ' .. (d and string.format('%.2f m', d) or 'Unavailable'))
            else
                imgui.Text('Active CP: none')
            end

            local nav = runtime.navigation
            if nav.active then
                imgui.Text(string.format('Nav: %s | recovery tahap %d | detour %d%s',
                    tostring(nav.purpose), nav.stage, nav.detours, nav.manual and ' | MANUAL' or ''))
            end

            imgui.Separator()
            imgui.Text('DIALOG READER')
            if runtime.lastDialog then
                imgui.Text('Dialog ID: ' .. tostring(runtime.lastDialog.id) ..
                    ' | Type: ' .. tostring(runtime.lastDialog.style))
                imgui.TextWrapped('Title: ' .. runtime.lastDialog.title)
                imgui.Text('Target level: ' .. tostring(cfg.general.target_level))
                imgui.Text('Target row (zero-based): ' ..
                    (runtime.dialogTargetRow ~= nil and tostring(runtime.dialogTargetRow) or 'Not found'))
                imgui.Text('Submitted selection index: ' ..
                    (runtime.dialogSelectionIndex ~= nil and tostring(runtime.dialogSelectionIndex) or 'Not received'))
                imgui.Text('Submitted row matches target: ' .. (runtime.dialogSelectionVerified and 'YES' or 'NO'))
                for i, row in ipairs(runtime.parsedDialogRows) do
                    local marker = row.isTarget and ' [TARGET]' or ''
                    imgui.TextWrapped(string.format('%d. %s%s', i, row.text, marker))
                end
            else
                imgui.Text('Belum ada dialog tertangkap.')
            end

            imgui.Separator()
            imgui.Text('DETECTORS')
            imgui.Text('MARITIM: ' .. (runtime.lastMaritimAt > 0 and 'Detected before' or 'Not detected'))
            imgui.Text('Completed jobs: ' .. tostring(cfg.stats.completed))
            imgui.InputText('Completion phrase', completion, 256)
            if imgui.Button('Save completion phrase', imgui.ImVec2(-1, 28)) then
                cfg.general.completion_pattern = ffi.string(completion)
                saveConfig()
                log('Completion phrase saved.')
            end

            imgui.Separator()
            imgui.TextWrapped('Y/N dikirim lewat emulasi tombol; gunakan tombol Tes untuk memastikan server menerimanya. Jika macet: kirim ulang task, path-node ped, lalu rute A* (maks. 2x), kemudian berhenti dengan ERROR.')

            if imgui.Button('Reset Emergency Stop', imgui.ImVec2(-1, 28)) then
                resetEmergency()
            end
            if imgui.Button('Close', imgui.ImVec2(-1, 26)) then
                runtime.showWindow = false
            end

            imgui.End()
            if not visible[0] then
                runtime.showWindow = false
                visible[0] = true
            end
        end
    )
end

local function togglePanel()
    runtime.showWindow = not runtime.showWindow
end

local function registerCommands()
    sampRegisterChatCommand('bmb', togglePanel)
    -- Alias lama tetap dipertahankan agar command sebelumnya tidak rusak.
    sampRegisterChatCommand('autojb', togglePanel)
    sampRegisterChatCommand('autojbstop', function()
        emergencyStop('Chat command /autojbstop')
    end)
end

function main()
    repeat wait(100) until isSampAvailable()

    if not okInicfg then
        log('Library inicfg tidak tersedia. Konfigurasi tidak akan tersimpan.')
    end
    if not okSampev then
        log('Library samp.events tidak tersedia. Detector chat/dialog/checkpoint tidak aktif.')
    end
    if not okImgui then
        log('mimgui tidak tersedia. Panel GUI tidak aktif.')
    else
        setupImgui()
    end

    registerCommands()
    runtime.initialized = true
    setState(STATE.IDLE, 'Loaded. Use /bmb to open the panel.')
    log('autoJB v0.5 loaded. Automation remains OFF.')

    while true do
        wait(100)
        if runtime.emergency then
            cfg.general.enabled = false
            stopNavigation()
        else
            local ok, err = pcall(function()
                navigationTick()
                cycleTick()
            end)
            if not ok then failCycle('Error internal: ' .. tostring(err)) end
        end
    end
end

if okSampev then
    function sampev.onServerMessage(color, text)
        handleChatMessage(text)
    end

    function sampev.onSetCheckpoint(position, radius)
        if type(position) == 'table' then
            handleCheckpoint(position.x, position.y, position.z, radius)
        end
    end

    function sampev.onDisableCheckpoint()
        handleCheckpointDisabled()
    end

    -- Banyak server memakai race checkpoint. Bila nama event ini tidak ada
    -- di versi samp.events yang terpasang, fungsi ini tidak pernah dipanggil.
    function sampev.onSetRaceCheckpoint(cpType, position, nextPosition, size)
        if type(position) == 'table' then
            handleCheckpoint(position.x, position.y, position.z, size)
        end
    end

    function sampev.onDisableRaceCheckpoint()
        handleCheckpointDisabled()
    end

    function sampev.onShowDialog(dialogId, style, title, button1, button2, text)
        handleDialogShown(dialogId, style, title, button1, button2, text)
    end

    function sampev.onSendDialogResponse(dialogId, button, listboxId, input)
        handleDialogResponse(dialogId, button, listboxId, input)
    end
end
