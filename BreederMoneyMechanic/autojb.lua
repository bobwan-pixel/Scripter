script_name('Breeder Money Mechanic')
script_author('Bobwan')
script_version('0.4.0-auto-dialog-selection')

require 'lib.moonloader'

--[[
    Breeder Money Mechanic - single-file foundation
    Target: GTA SA 1.0 US / SA-MP 0.3.7 R1 / MoonLoader

    Implemented in this build:
      - ImGui control panel (mimgui)
      - INI persistence (inicfg)
      - Capture CP Job and CP AFK coordinates
      - SA-MP checkpoint event reader
      - MARITIM and configurable completion chat detection
      - Dialog parsing and automatic visible list-row selection
      - State/status display and Emergency Stop
      - Native GTA pedestrian route task with arrival/stuck monitoring
      - Optional return navigation to the saved AFK coordinate

    Still manual / not implemented:
      - Pressing Y/N automatically
      - True custom obstacle-aware pathfinding

    Navigation uses GTA's native taskGoToCoordAnyMeans route task. It is not
    guaranteed to handle every interior, obstacle, or server-specific situation.
]]

local okSampev, sampev = pcall(require, 'samp.events')
local okImgui, imgui = pcall(require, 'mimgui')
local okInicfg, inicfg = pcall(require, 'inicfg')

local defaults = {
    general = {
        enabled = false,
        target_level = 1,
        auto_walk = false,
        auto_return_afk = false,
        auto_select_level = true,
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

local runtime = {
    state = STATE.IDLE,
    status = 'Ready. Automation is disabled.',
    showWindow = false,
    emergency = false,
    checkpoint = { active = false, x = 0.0, y = 0.0, z = 0.0, radius = 0.0 },
    lastDialog = nil,
    lastChat = '',
    lastMaritimAt = 0,
    lastCompletionAt = 0,
    lastError = '',
    navigation = { active = false, target = nil, purpose = nil, lastX = nil, lastY = nil, lastZ = nil, lastProgressAt = 0, startedAt = 0, retries = 0 },
    parsedDialogRows = {},
    dialogRecognized = false,
    dialogTargetRow = nil,
    dialogSelectionVerified = false,
    dialogSelectionIndex = nil,
    dialogAutoPending = false,
    dialogAutoAttempted = false,
    initialized = false
}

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
    runtime.status = message or nextState
    log(runtime.status)
end

local stopNavigation

local function emergencyStop(reason)
    cfg.general.enabled = false
    stopNavigation()
    runtime.emergency = true
    setState(STATE.STOPPED, 'EMERGENCY STOP: ' .. tostring(reason or 'Manual stop'))
    saveConfig()
end

local function getPosition()
    if not isCharInAnyCar(PLAYER_PED) and doesCharExist(PLAYER_PED) then
        local x, y, z = getCharCoordinates(PLAYER_PED)
        return tonumber(x), tonumber(y), tonumber(z)
    end
    return nil, nil, nil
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

local function containsPlain(haystack, needle)
    haystack, needle = tostring(haystack or ''), tostring(needle or '')
    if needle == '' then return false end
    return haystack:lower():find(needle:lower(), 1, true) ~= nil
end

stopNavigation = function()
    if runtime.navigation.active then
        pcall(clearCharTasksImmediately, PLAYER_PED)
    end
    runtime.navigation.active = false
    runtime.navigation.target = nil
    runtime.navigation.purpose = nil
end

local function startNavigation(x, y, z, purpose)
    if not cfg.general.auto_walk then
        runtime.status = 'Auto Walk OFF. Tujuan tercatat, tetapi karakter tidak digerakkan.'
        return false
    end
    if isCharInAnyCar(PLAYER_PED) then
        runtime.status = 'Navigasi dibatalkan: keluar dari kendaraan terlebih dahulu.'
        setState(STATE.ERROR, runtime.status)
        return false
    end
    local ok, err = pcall(taskGoToCoordAnyMeans, PLAYER_PED, x, y, z, 4, -1)
    if not ok then
        runtime.lastError = tostring(err)
        setState(STATE.ERROR, 'Gagal memulai navigasi: ' .. tostring(err))
        return false
    end
    local px, py, pz = getPosition()
    runtime.navigation.active = true
    runtime.navigation.target = { x = x, y = y, z = z }
    runtime.navigation.purpose = purpose
    runtime.navigation.lastX, runtime.navigation.lastY, runtime.navigation.lastZ = px, py, pz
    runtime.navigation.lastProgressAt = os.clock()
    runtime.navigation.startedAt = os.clock()
    runtime.navigation.retries = 0
    if purpose == 'job' then
        setState(STATE.MOVING_TO_JOB, 'Berjalan menuju CP Job menggunakan route task GTA.')
    elseif purpose == 'checkpoint' then
        setState(STATE.MOVING_TO_CHECKPOINT, 'Berjalan menuju checkpoint server.')
    elseif purpose == 'afk' then
        setState(STATE.RETURNING_TO_AFK, 'Kembali menuju koordinat AFK.')
    end
    return true
end

local function navigationTick()
    local nav = runtime.navigation
    if not nav.active or not nav.target then return end
    if not cfg.general.enabled or runtime.emergency then
        stopNavigation()
        return
    end
    if isCharInAnyCar(PLAYER_PED) then
        stopNavigation()
        setState(STATE.ERROR, 'Navigasi dihentikan karena karakter masuk kendaraan.')
        return
    end
    local x, y, z = getPosition()
    if not x then return end
    local t = nav.target
    local dx, dy, dz = t.x - x, t.y - y, t.z - z
    local dist = math.sqrt(dx * dx + dy * dy + dz * dz)
    if dist <= 2.5 then
        local purpose = nav.purpose
        stopNavigation()
        if purpose == 'job' then
            setState(STATE.ACTIVATING_JOB, 'Tiba di CP Job. Tekan Y secara manual untuk memulai job.')
        elseif purpose == 'checkpoint' then
            setState(STATE.COMPLETING_TASK, 'Tiba di checkpoint. Interaksi N tetap manual.')
        elseif purpose == 'afk' then
            setState(STATE.WAITING_FOR_WORK, 'Tiba di koordinat AFK. Menunggu pesan MARITIM berikutnya.')
        end
        return
    end
    local moved = 0
    if nav.lastX then
        local mx, my, mz = x - nav.lastX, y - nav.lastY, z - nav.lastZ
        moved = math.sqrt(mx * mx + my * my + mz * mz)
    end
    if moved >= 0.75 then
        nav.lastProgressAt = os.clock()
        nav.lastX, nav.lastY, nav.lastZ = x, y, z
    elseif os.clock() - nav.lastProgressAt >= 15 then
        stopNavigation()
        setState(STATE.ERROR, 'Navigasi macet lebih dari 15 detik. Periksa jalan/halangan, lalu Start ulang.')
        return
    end
    if os.clock() - nav.startedAt >= 180 then
        stopNavigation()
        setState(STATE.ERROR, 'Navigasi timeout 180 detik. Auto Walk dihentikan demi keamanan.')
    end
end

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
    setState(STATE.WAITING_FOR_WORK, 'Waiting for MARITIM work-available message.')
    saveConfig()
end

local function stopAutomation()
    cfg.general.enabled = false
    stopNavigation()
    setState(STATE.STOPPED, 'Automation stopped manually.')
    saveConfig()
end

local function resetEmergency()
    runtime.emergency = false
    stopNavigation()
    cfg.general.enabled = false
    setState(STATE.IDLE, 'Emergency reset. Automation remains disabled.')
    saveConfig()
end

local function handleChatMessage(message)
    message = tostring(message or '')
    runtime.lastChat = message

    if containsPlain(message, cfg.general.maritim_pattern) then
        runtime.lastMaritimAt = os.clock()
        if cfg.general.enabled and runtime.state == STATE.WAITING_FOR_WORK then
            startNavigation(cfg.coordinates.job_x, cfg.coordinates.job_y, cfg.coordinates.job_z, 'job')
        end
    end

    local completionPattern = tostring(cfg.general.completion_pattern or '')
    if completionPattern ~= '' and containsPlain(message, completionPattern) then
        runtime.lastCompletionAt = os.clock()
        cfg.stats.completed = (tonumber(cfg.stats.completed) or 0) + 1
        saveConfig()
        if cfg.general.enabled then
            if cfg.general.auto_return_afk and cfg.general.auto_walk and cfg.coordinates.afk_set then
                startNavigation(cfg.coordinates.afk_x, cfg.coordinates.afk_y, cfg.coordinates.afk_z, 'afk')
            else
                setState(STATE.WAITING_FOR_WORK, 'Job selesai. Auto Return AFK tidak aktif; kembali manual ke area AFK.')
            end
        end
    end
end


local function stripSampColors(text)
    return tostring(text or ''):gsub('{%x%x%x%x%x%x}', '')
end

local function parseLevelRows(dialogText)
    local rows = {}
    local targetLevel = tonumber(cfg.general.target_level) or 1
    local rowIndex = 0
    local normalized = tostring(dialogText or ''):gsub('\r\n', '\n'):gsub('\r', '\n')

    normalized = normalized:gsub('\n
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

local function autoSelectDialogRow(dialogId, targetRow)
    if not cfg.general.enabled or not cfg.general.auto_select_level then return end
    if type(lua_thread) ~= 'table' or type(lua_thread.create) ~= 'function' then
        runtime.status = 'Auto select gagal: lua_thread tidak tersedia.'
        log(runtime.status)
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
            sampCloseCurrentDialogWithButton(0)
        end)
        runtime.dialogAutoPending = false
        if not ok then
            runtime.dialogSelectionVerified = false
            runtime.status = 'Auto select dibatalkan: ' .. tostring(err)
            log(runtime.status)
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

    if tonumber(dialogType) ~= 2 and tonumber(dialogType) ~= 4 then
        runtime.dialogRecognized = false
        runtime.status = 'Dialog bukan list/tablist. Pemilihan level dibatalkan.'
        return
    end

    local rows, targetRow, ok, message = parseLevelRows(text)
    runtime.parsedDialogRows = rows
    runtime.dialogTargetRow = targetRow
    runtime.dialogRecognized = ok

    if ok then
        runtime.status = message
        if cfg.general.enabled then
            setState(STATE.READING_LEVEL_DIALOG, runtime.status)
            autoSelectDialogRow(dialogId, targetRow)
        end
    else
        runtime.status = 'Dialog level tidak valid: ' .. message
        log(runtime.status)
    end
end

local function handleDialogResponse(dialogId, button, listboxId, input)
    if not runtime.lastDialog or tonumber(dialogId) ~= runtime.lastDialog.id then return end
    local chosen = tonumber(listboxId)
    runtime.dialogSelectionIndex = chosen
    runtime.dialogSelectionVerified = runtime.dialogRecognized
        and runtime.dialogTargetRow ~= nil
        and chosen == runtime.dialogTargetRow

    if runtime.dialogSelectionVerified then
        runtime.status = 'Berhasil memilih Level ' .. tostring(cfg.general.target_level) ..
            ' pada indeks ' .. tostring(chosen) .. '. Respons dialog sudah cocok.'
    else
        runtime.status = 'Respons dialog tidak cocok dengan level target. Periksa format dialog server.'
        log(runtime.status)
    end
end

local function handleCheckpoint(x, y, z, radius)
    runtime.checkpoint.active = true
    runtime.checkpoint.x = tonumber(x) or 0.0
    runtime.checkpoint.y = tonumber(y) or 0.0
    runtime.checkpoint.z = tonumber(z) or 0.0
    runtime.checkpoint.radius = tonumber(radius) or 0.0
    runtime.status = string.format('Checkpoint received: %.2f, %.2f, %.2f',
        runtime.checkpoint.x, runtime.checkpoint.y, runtime.checkpoint.z)
    if cfg.general.enabled and cfg.general.auto_walk then
        startNavigation(runtime.checkpoint.x, runtime.checkpoint.y, runtime.checkpoint.z, 'checkpoint')
    end
end

local function setupImgui()
    if not okImgui then return end

    local visible = imgui.new.bool(true)
    local level = imgui.new.int(math.max(0, math.min(4, (tonumber(cfg.general.target_level) or 1) - 1)))
    local completion = imgui.new.char[256]()
    local autoWalk = imgui.new.bool(cfg.general.auto_walk == true)
    local autoReturn = imgui.new.bool(cfg.general.auto_return_afk == true)
    local ffi = require 'ffi'
    ffi.copy(completion, tostring(cfg.general.completion_pattern or ''))

    local levels = { 'Level 1', 'Level 2', 'Level 3', 'Level 4', 'Level 5' }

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

    imgui.OnFrame(
        function() return runtime.showWindow end,
        function()
            imgui.SetNextWindowSize(imgui.ImVec2(470, 560), imgui.Cond.FirstUseEver)
            imgui.Begin('Breeder Money Mechanic | autojb', visible)

            imgui.TextColored(imgui.ImVec4(0.38, 0.82, 1.0, 1.0),
                'SA-MP 0.3.7 R1  |  Single-file prototype')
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
            if imgui.Checkbox('Auto Walk (native GTA route)', autoWalk) then
                cfg.general.auto_walk = autoWalk[0]
                if not cfg.general.auto_walk then stopNavigation() end
                saveConfig()
            end
            if imgui.Checkbox('Auto Return AFK after completion', autoReturn) then
                cfg.general.auto_return_afk = autoReturn[0]
                saveConfig()
            end
            local autoSelect = imgui.new.bool(cfg.general.auto_select_level == true)
            if imgui.Checkbox('Auto Select Target Level', autoSelect) then
                cfg.general.auto_select_level = autoSelect[0]
                saveConfig()
            end
            if imgui.Combo('Target level', level, levels, #levels) then
                cfg.general.target_level = level[0] + 1
                runtime.dialogTargetRow = nil
                runtime.dialogSelectionVerified = false
                saveConfig()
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
            imgui.TextWrapped('Dialog level: script menggeser highlight ke baris target, memverifikasi indeks, lalu mengonfirmasi otomatis. Tekan Y/N masih manual. Navigasi memakai route task GTA, bukan pathfinding kustom.')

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
    log('autoJB prototype loaded. Automation remains OFF.')

    while true do
        wait(250)
        if runtime.emergency then
            cfg.general.enabled = false
            stopNavigation()
        else
            navigationTick()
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
        runtime.checkpoint.active = false
        runtime.status = 'Checkpoint disabled by server.'
    end

    function sampev.onShowDialog(dialogId, style, title, button1, button2, text)
        handleDialogShown(dialogId, style, title, button1, button2, text)
    end

    function sampev.onSendDialogResponse(dialogId, button, listboxId, input)
        handleDialogResponse(dialogId, button, listboxId, input)
    end
end
, '')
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
    runtime.dialogTargetRow = nil
    runtime.parsedDialogRows = {}

    if tonumber(dialogType) ~= 2 and tonumber(dialogType) ~= 4 then
        runtime.dialogRecognized = false
        runtime.status = 'Dialog bukan list/tablist. Pemilihan level dibatalkan.'
        return
    end

    local rows, targetRow, ok, message = parseLevelRows(text)
    runtime.parsedDialogRows = rows
    runtime.dialogTargetRow = targetRow
    runtime.dialogRecognized = ok

    if ok then
        runtime.status = message .. ' Menunggu respons selection aktual.'
        if cfg.general.enabled then setState(STATE.READING_LEVEL_DIALOG, runtime.status) end
    else
        runtime.status = 'Dialog level tidak valid: ' .. message
        log(runtime.status)
    end
end

local function handleDialogResponse(dialogId, button, listboxId, input)
    if not runtime.lastDialog or tonumber(dialogId) ~= runtime.lastDialog.id then return end
    local chosen = tonumber(listboxId)
    runtime.dialogSelectionIndex = chosen
    runtime.dialogSelectionVerified = runtime.dialogRecognized
        and runtime.dialogTargetRow ~= nil
        and chosen == runtime.dialogTargetRow

    if runtime.dialogSelectionVerified then
        runtime.status = 'Audit respons: indeks ' .. tostring(chosen) ..
            ' cocok dengan target level ' .. tostring(cfg.general.target_level) .. '. Ini pemeriksaan setelah respons dikirim.'
    else
        runtime.status = 'Audit respons gagal: indeks tidak cocok / tidak terbaca. Tidak ada pemilihan otomatis.'
    end
end

local function handleCheckpoint(x, y, z, radius)
    runtime.checkpoint.active = true
    runtime.checkpoint.x = tonumber(x) or 0.0
    runtime.checkpoint.y = tonumber(y) or 0.0
    runtime.checkpoint.z = tonumber(z) or 0.0
    runtime.checkpoint.radius = tonumber(radius) or 0.0
    runtime.status = string.format('Checkpoint received: %.2f, %.2f, %.2f',
        runtime.checkpoint.x, runtime.checkpoint.y, runtime.checkpoint.z)
    if cfg.general.enabled and cfg.general.auto_walk then
        startNavigation(runtime.checkpoint.x, runtime.checkpoint.y, runtime.checkpoint.z, 'checkpoint')
    end
end

local function setupImgui()
    if not okImgui then return end

    local visible = imgui.new.bool(true)
    local level = imgui.new.int(math.max(0, math.min(4, (tonumber(cfg.general.target_level) or 1) - 1)))
    local completion = imgui.new.char[256]()
    local autoWalk = imgui.new.bool(cfg.general.auto_walk == true)
    local autoReturn = imgui.new.bool(cfg.general.auto_return_afk == true)
    local ffi = require 'ffi'
    ffi.copy(completion, tostring(cfg.general.completion_pattern or ''))

    local levels = { 'Level 1', 'Level 2', 'Level 3', 'Level 4', 'Level 5' }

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

    imgui.OnFrame(
        function() return runtime.showWindow end,
        function()
            imgui.SetNextWindowSize(imgui.ImVec2(470, 560), imgui.Cond.FirstUseEver)
            imgui.Begin('Breeder Money Mechanic | autojb', visible)

            imgui.TextColored(imgui.ImVec4(0.38, 0.82, 1.0, 1.0),
                'SA-MP 0.3.7 R1  |  Single-file prototype')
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
            if imgui.Checkbox('Auto Walk (native GTA route)', autoWalk) then
                cfg.general.auto_walk = autoWalk[0]
                if not cfg.general.auto_walk then stopNavigation() end
                saveConfig()
            end
            if imgui.Checkbox('Auto Return AFK after completion', autoReturn) then
                cfg.general.auto_return_afk = autoReturn[0]
                saveConfig()
            end
            if imgui.Combo('Target level', level, levels, #levels) then
                cfg.general.target_level = level[0] + 1
                runtime.dialogTargetRow = nil
                runtime.dialogSelectionVerified = false
                saveConfig()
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
            imgui.TextWrapped('Navigasi memakai route task bawaan GTA, bukan pathfinding kustom. Tekan Y/N dan pilih level tetap manual. Jika karakter macet, script menghentikan navigasi.')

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

local function registerCommands()
    sampRegisterChatCommand('autojb', function()
        runtime.showWindow = not runtime.showWindow
    end)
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
    setState(STATE.IDLE, 'Loaded. Use /autojb to open the panel.')
    log('autoJB prototype loaded. Automation remains OFF.')

    while true do
        wait(250)
        if runtime.emergency then
            cfg.general.enabled = false
            stopNavigation()
        else
            navigationTick()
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
        runtime.checkpoint.active = false
        runtime.status = 'Checkpoint disabled by server.'
    end

    function sampev.onShowDialog(dialogId, style, title, button1, button2, text)
        handleDialogShown(dialogId, style, title, button1, button2, text)
    end

    function sampev.onSendDialogResponse(dialogId, button, listboxId, input)
        handleDialogResponse(dialogId, button, listboxId, input)
    end
end
