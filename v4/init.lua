-- Hammerspoon Config
-- Dictation: Ctrl+D to record -> macOS 26 Speech (offline) -> auto paste
--   Ctrl+D again = stop and paste. ESC while recording = cancel.

require("hs.ipc")
pcall(require, "sd-backup")  -- optional personal module (DJI SD card backup); absent on other machines

local dictateTask = nil
local state = "idle"  -- idle / recording / processing
local refreshMicButton = function() end  -- replaced by the iTerm2 mic button below
local liveCanvas = nil
local liveTimer = nil
local startTime = 0
local sourceWindow = nil  -- remember where Ctrl+D was pressed
local dictateScript = os.getenv("HOME") .. "/.hammerspoon/dictate.sh"
local dictatePidFile = "/tmp/hs_dictate.pid"

-- Hotkey-level events go to the same log dictate.sh writes. Without this, a
-- press that never reaches dictate.sh (ignored during processing, recorder not
-- yet spawned) leaves no trace, and "dictation sometimes does nothing" cannot
-- be diagnosed after the fact.
local hsLogFile = os.getenv("HOME") .. "/.claude-local/hammerspoon/dictate.log"
local function hslog(msg)
    local f = io.open(hsLogFile, "a")
    if f then
        f:write(os.date("%Y-%m-%d %H:%M:%S") .. " hs: " .. msg .. "\n")
        f:close()
    end
end
local dictateWatchdog = nil
local dictateCancelled = false
local escArmedAt = nil  -- time of the first ESC during recording (double ESC cancels)

-- Stop `rec` by the PID it wrote, not by pkill pattern: a fast double-tap can
-- fire before `rec` exists, and a pattern-matched signal is then lost forever.
local function stopRecording()
    local f = io.open(dictatePidFile, "r")
    if f then
        local pid = (f:read("*a") or ""):match("%d+")
        f:close()
        if pid then
            os.execute("kill -INT " .. pid .. " 2>/dev/null")
            return true
        end
    end
    -- PID file not written yet: fall back to the pattern, then retry shortly.
    os.execute("pkill -INT -f 'rec -q /tmp/hs_dictate.wav' 2>/dev/null")
    return false
end

local function createOverlay()
    local screen = hs.screen.mainScreen():frame()
    local w, h = 300, 60
    local x = (screen.w - w) / 2
    local y = 60

    liveCanvas = hs.canvas.new({x = x, y = y, w = w, h = h})
    liveCanvas:appendElements(
        {type = "rectangle", fillColor = {red = 0.8, green = 0.1, blue = 0.1, alpha = 0.9},
         roundedRectRadii = {xRadius = 12, yRadius = 12}},
        {type = "text", text = "🎤 Recording... 0s",
         textColor = {red = 1, green = 1, blue = 1, alpha = 1},
         textSize = 18, textAlignment = "center",
         frame = {x = "0%", y = "15%", w = "100%", h = "70%"}}
    )
    liveCanvas:level(hs.canvas.windowLevels.overlay)
    liveCanvas:show()

    startTime = hs.timer.secondsSinceEpoch()
    liveTimer = hs.timer.doEvery(1, function()
        local elapsed = math.floor(hs.timer.secondsSinceEpoch() - startTime)
        if liveCanvas and state == "recording" then
            liveCanvas[2].text = "🎤 Recording... " .. elapsed .. "s"
        end
    end)
end

local function showProcessing()
    if liveTimer then liveTimer:stop(); liveTimer = nil end
    if liveCanvas then
        liveCanvas[1].fillColor = {red = 0.2, green = 0.2, blue = 0.8, alpha = 0.9}
        liveCanvas[2].text = "⏳ Processing..."
    end
end

local function destroyOverlay()
    if liveTimer then liveTimer:stop(); liveTimer = nil end
    if liveCanvas then liveCanvas:delete(); liveCanvas = nil end
end

local stuckTimer = nil  -- per-stop timer: escalates a stuck stop, then resets

local function resetDictation()
    if dictateWatchdog then dictateWatchdog:stop(); dictateWatchdog = nil end
    if stuckTimer then stuckTimer:stop(); stuckTimer = nil end
    destroyOverlay()
    state = "idle"
    refreshMicButton()
    dictateTask = nil
end

-- Paste, then either keep the dictated text in the clipboard or restore what was there.
--
-- KEEP_DICTATION_IN_CLIPBOARD = true (default since 2026-09-02): a paste that fails to land
-- (focus glitch, slow app) is one Cmd+V away instead of a re-dictation. Cost: the dictation
-- overwrites whatever you had copied.
-- false: the previous clipboard is restored 0.4s after the paste, with a guard so two quick
-- dictations cannot chain and restore the first one's text instead of your real content.
local KEEP_DICTATION_IN_CLIPBOARD = true
local clipSaved = nil
local clipRestoreTimer = nil

local function pasteText(text)
    local app = hs.application.frontmostApplication()
    hslog("paste -> " .. (app and app:name() or "?") .. " (" .. #text .. " chars"
          .. (KEEP_DICTATION_IN_CLIPBOARD and ", kept in clipboard)" or ")"))
    if KEEP_DICTATION_IN_CLIPBOARD then
        hs.pasteboard.setContents(text)
        hs.eventtap.keyStroke({"cmd"}, "v")
        return
    end
    if clipRestoreTimer then
        clipRestoreTimer:stop()
        clipRestoreTimer = nil
    else
        clipSaved = hs.pasteboard.getContents()
    end
    local original = clipSaved
    hs.pasteboard.setContents(text)
    hs.eventtap.keyStroke({"cmd"}, "v")
    clipRestoreTimer = hs.timer.doAfter(0.4, function()
        clipRestoreTimer = nil
        clipSaved = nil
        if original then hs.pasteboard.setContents(original) end
    end)
end

-- Wait for focus to actually land before pasting. A fixed 0.2s delay races with
-- slow or cross-Space activation and can drop the text into the wrong window.
local function focusThenPaste(win, text, attempt)
    attempt = attempt or 1
    local target = hs.window.focusedWindow()
    if win and (not target or target:id() ~= win:id()) then
        if attempt > 10 then  -- ~1s; window likely closed during recording
            hs.pasteboard.setContents(text)
            hs.alert.show("Dictation copied to clipboard (target window gone)", 3)
            return
        end
        win:focus()
        hs.timer.doAfter(0.1, function() focusThenPaste(win, text, attempt + 1) end)
        return
    end
    pasteText(text)
end

-- v6: what the user was looking at when they started talking, for the corrector.
--
-- The corrector sees one sentence and has to guess whether "프로덕션" is
-- "production" or "prediction". The window in front of the user usually settles
-- it: a Terminal showing a Claude conversation about a paper's introduction, a
-- Word document titled with the manuscript's name. Captured at recording *start*
-- (what prompted the utterance) and written to a file, since the text can be a
-- few KB and this must not add latency to the paste.
--
-- Terminal.app is the only app whose visible text is read; other apps
-- contribute just their name and window title. Owner-only file: screen text is
-- as sensitive as the transcript.
local ctxFile = "/tmp/hs_dictate.ctx"
local function captureContext(win)
    local ok, err = pcall(function()
        local app = win and win:application()
        local appName = app and app:name() or ""
        local title = win and win:title() or ""
        local lines = { "app: " .. appName, "window: " .. title }
        if appName == "Terminal" then
            local ok2, text = hs.osascript.applescript(
                [[tell application "Terminal" to get contents of selected tab of front window]])
            if ok2 and type(text) == "string" then
                text = text:gsub("%s+\n", "\n")  -- drop trailing pad on each row
                if #text > 1500 then text = text:sub(-1500) end
                table.insert(lines, "screen:\n" .. text)
            end
        end
        local f = io.open(ctxFile, "w")
        if f then
            f:write(table.concat(lines, "\n"))
            f:close()
            os.execute("chmod 600 " .. ctxFile)
        end
    end)
    if not ok then os.remove(ctxFile) end
end

local function cancelDictation()
    if state ~= "recording" then return false end
    dictateCancelled = true
    stopRecording()
    if dictateTask then dictateTask:terminate() end
    resetDictation()
    hs.alert.show("Dictation cancelled", 1)
    return true
end

local function toggleDictation()
    if state == "processing" then
        -- Cannot start a new one yet. Say so: a silently dropped press is
        -- indistinguishable from a broken hotkey.
        hslog("hotkey ignored: still processing")
        hs.alert.show("Still processing previous dictation", 1)
        return
    end

    if state == "recording" then
        -- Stop recording
        state = "processing"
        refreshMicButton()
        showProcessing()
        hslog("stop")
        -- 2026-10-13: "Processing..." could sit for minutes with nothing in the
        -- log (rec ignoring SIGINT, or a hung step after it). At 3s, if rec is
        -- still alive (dictate.sh removes the PID file once rec exits), send
        -- TERM. At 45s, give up: keep the audio in rescue/ and free Ctrl+D.
        local stopAt = hs.timer.secondsSinceEpoch()
        stuckTimer = hs.timer.doEvery(3, function()
            if state ~= "processing" then return end
            local elapsed = hs.timer.secondsSinceEpoch() - stopAt
            local f = io.open(dictatePidFile, "r")
            if f then
                local pid = (f:read("*a") or ""):match("%d+")
                f:close()
                if pid then
                    hslog("stop: rec still running after " .. math.floor(elapsed) .. "s, sending TERM")
                    os.execute("kill -TERM " .. pid .. " 2>/dev/null")
                end
            end
            if elapsed >= 45 then
                local rescue = os.getenv("HOME") .. "/.claude-local/hammerspoon/rescue"
                local dest = rescue .. "/" .. os.date("%Y%m%d-%H%M%S") .. ".wav"
                os.execute("mkdir -p '" .. rescue .. "' && chmod 700 '" .. rescue
                           .. "' && cp /tmp/hs_dictate.wav '" .. dest .. "' 2>/dev/null")
                hslog("stuck in processing " .. math.floor(elapsed) .. "s, reset (audio -> " .. dest .. ")")
                dictateCancelled = true  -- suppress the terminated task's error alert
                if dictateTask then dictateTask:terminate() end
                resetDictation()
                hs.alert.show("Dictation stuck - reset. Audio kept in rescue/. Press Ctrl+D again", 4)
            end
        end)
        if not stopRecording() then
            -- PID file not there yet: `rec` has not spawned (opening a
            -- Bluetooth input can take over a second). A single retry at
            -- 0.35s used to be the only attempt; if it also missed, the
            -- recorder ran on for up to 300s with the overlay stuck on
            -- "Processing...". Retry until it appears, up to ~3s.
            hslog("stop: recorder not spawned yet, retrying")
            local tries = 0
            local retry
            retry = hs.timer.doEvery(0.25, function()
                tries = tries + 1
                if stopRecording() or state ~= "processing" or tries >= 12 then
                    retry:stop()
                    if tries >= 12 then
                        -- 2026-09-02: leaving this to the 330s watchdog kept Ctrl+D dead for
                        -- over 4 minutes ("hotkey ignored: still processing" x10). Reset now.
                        hslog("stop: recorder never spawned, resetting now")
                        if dictateTask then dictateTask:terminate() end
                        resetDictation()
                        hs.alert.show("Recorder did not start - press Ctrl+D again", 3)
                    end
                end
            end)
        end
        return
    end

    -- Start recording - remember current window
    hslog("start")
    state = "recording"
    refreshMicButton()
    dictateCancelled = false
    sourceWindow = hs.window.focusedWindow()
    createOverlay()
    captureContext(sourceWindow)

    dictateTask = hs.task.new("/bin/zsh", function(exitCode, stdout, stderr)
        if dictateCancelled then return end
        hslog("pipeline done: exit " .. tostring(exitCode))

        local text = ""
        if stdout then
            text = stdout:gsub("^%s+", ""):gsub("%s+$", "")
        end

        resetDictation()

        -- Distinguish a real error from genuine silence: reporting a broken
        -- setup as "no speech" sends the user hunting for a mic problem.
        if exitCode ~= 0 and exitCode ~= 2 then
            local msg = (stderr or ""):gsub("%s+$", "")
            if msg == "" then msg = "exit " .. tostring(exitCode) end
            hslog("error: " .. msg)
            hs.alert.show("Dictation error: " .. msg, 4)
            return
        end

        if exitCode == 2 or text == "" then
            hslog("no speech (exit " .. tostring(exitCode) .. ")")
            hs.alert.show("No speech detected", 2)
            return
        end

        -- Always wrap in <...>: the inline-comment convention applies everywhere,
        -- not just terminals.
        text = "<" .. text .. ">"

        focusThenPaste(sourceWindow, text)
    -- DICTATE_DEBUG=1 logs each run (timing, silence-gate decisions, and the
    -- Gemini correction's before/after) to dictate.log. Set here rather than in a
    -- shell rc because Hammerspoon's non-interactive zsh reads neither ~/.zshrc
    -- nor ~/.zprofile -- the same trap that left v2's correction step silently
    -- dead for months.
    end, {"-c", "DICTATE_DEBUG=1 " .. dictateScript})

    if not dictateTask:start() then
        resetDictation()
        hs.alert.show("Dictation failed to start", 3)
        return
    end

    -- Watchdog: without this a hung transcription leaves state = "processing"
    -- and Ctrl+D dead until a manual Hammerspoon reload.
    dictateWatchdog = hs.timer.doAfter(330, function()
        if state == "idle" then return end
        hslog("watchdog reset from state=" .. state)
        stopRecording()
        if dictateTask then dictateTask:terminate() end
        resetDictation()
        hs.alert.show("Dictation timed out - reset", 3)
    end)
end

hs.hotkey.bind({"ctrl"}, "d", toggleDictation)

-- iTerm2 mic button (2026-12-11): a click does exactly what Ctrl+D does. Sits at the
-- right end of Claude Code's prompt row, near the window bottom, like the mic in
-- ChatGPT's input bar. The prompt row's center is about 63pt above the window's
-- bottom edge with Monaco 12 (rule + status line + mode line below it); with
-- another font size, adjust MIC_BOTTOM_INSET.
-- Shown only while iTerm2 is frontmost: a click on a background window's button
-- would paste into whatever app actually has focus. clickActivating(false) keeps
-- iTerm2 focused through the click, so the paste lands back in that window.
-- Gray = idle, red = recording, blue = processing.
local MIC_COLORS = {
    idle       = {white = 0.45, alpha = 0.9},
    recording  = {red = 0.85, green = 0.1, blue = 0.1, alpha = 0.95},
    processing = {red = 0.2, green = 0.2, blue = 0.8, alpha = 0.95},
}
local MIC_SIZE, MIC_RIGHT_INSET, MIC_BOTTOM_INSET = 22, 14, 72  -- bottom inset = window bottom to button top
local WHITE = {white = 1, alpha = 1}

local micButton = hs.canvas.new({x = 0, y = 0, w = MIC_SIZE, h = MIC_SIZE})
micButton:appendElements(
    {type = "circle", action = "fill", fillColor = MIC_COLORS.idle},
    {type = "rectangle", action = "fill", fillColor = WHITE,
     frame = {x = 8.5, y = 4, w = 5, h = 9}, roundedRectRadii = {xRadius = 2.5, yRadius = 2.5}},
    {type = "arc", action = "stroke", strokeColor = WHITE, strokeWidth = 1.5, arcRadii = false,
     center = {x = 11, y = 10}, radius = 5.5, startAngle = 90, endAngle = 270},
    {type = "segments", action = "stroke", strokeColor = WHITE, strokeWidth = 1.5,
     coordinates = {{x = 11, y = 15.5}, {x = 11, y = 18}}},
    {type = "segments", action = "stroke", strokeColor = WHITE, strokeWidth = 1.5,
     coordinates = {{x = 8, y = 18}, {x = 14, y = 18}}}
)
micButton:level(hs.canvas.windowLevels.floating)
micButton:behavior(hs.canvas.windowBehaviors.canJoinAllSpaces)
micButton:clickActivating(false)
micButton:canvasMouseEvents(true, false, false, false)
micButton:mouseCallback(function(_, message)
    if message == "mouseDown" then toggleDictation() end
end)

refreshMicButton = function()
    micButton[1].fillColor = MIC_COLORS[state] or MIC_COLORS.idle
    local app = hs.application.frontmostApplication()
    local win = hs.window.focusedWindow()
    if not (app and app:bundleID() == "com.googlecode.iterm2" and win
            and win:isStandard() and not win:isFullScreen()) then
        micButton:hide()
        return
    end
    local f = win:frame()
    micButton:topLeft({x = f.x + f.w - MIC_RIGHT_INSET - MIC_SIZE, y = f.y + f.h - MIC_BOTTOM_INSET})
    micButton:show()
end

micWindowFilter = hs.window.filter.new(false):setAppFilter("iTerm2", {})
micWindowFilter:subscribe({
    hs.window.filter.windowFocused, hs.window.filter.windowUnfocused,
    hs.window.filter.windowMoved, hs.window.filter.windowMinimized,
    hs.window.filter.windowDestroyed, hs.window.filter.windowFullscreened,
    hs.window.filter.windowUnfullscreened,
}, function() refreshMicButton() end)
micAppWatcher = hs.application.watcher.new(function(_, event)
    if event == hs.application.watcher.activated or event == hs.application.watcher.deactivated then
        refreshMicButton()
    end
end)
micAppWatcher:start()
refreshMicButton()

-- Dictation history (2026-09-02): Ctrl+Shift+D (or a menubar item that calls showDictationHistory) lists the
-- final text of recent dictations from dictate.log, newest first. Typing filters; choosing an
-- entry copies it to the clipboard so a missed paste can be redone without re-dictating.
function showDictationHistory()
    local f = io.open(hsLogFile, "r")
    if not f then hs.alert.show("dictate.log not found", 2) return end
    local rows = {}
    for line in f:lines() do
        local ts, text = line:match("^(%d%d%d%d%-%d%d%-%d%d %d%d:%d%d:%d%d) OK: (.+)$")
        if ts then table.insert(rows, 1, { text = text, subText = ts }) end
        if #rows > 300 then table.remove(rows) end
    end
    f:close()
    if #rows == 0 then hs.alert.show("No dictations logged yet", 2) return end
    local chooser = hs.chooser.new(function(choice)
        if choice then
            hs.pasteboard.setContents(choice.text)
            hs.alert.show("Copied: " .. choice.text:sub(1, 40), 2)
        end
    end)
    chooser:placeholderText("Dictation history: type to search, Enter copies to clipboard")
    chooser:searchSubText(true)
    chooser:choices(rows)
    chooser:show()
end
hs.hotkey.bind({"ctrl", "shift"}, "d", showDictationHistory)

-- Reload config
hs.hotkey.bind({"cmd", "alt", "ctrl"}, "r", function()
    os.execute("pkill -f 'rec -q /tmp/hs_dictate.wav' 2>/dev/null")
    hs.reload()
end)
