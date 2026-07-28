-- ============================================================================
-- Electro-Harmonix 95000 Performance Loop Laboratory
-- Electra One Mini companion script
--
-- Continuous CCs (volumes, pans…) are handled by the preset JSON.
-- Footswitches / buttons are sent from Lua as MIDI Program Change (manual
-- p.37) so we avoid parameterMap fights from shared carriers.
--
-- MIDI map (95000 User Reference Manual v1.0):
--   CC7  MASTER LVL · CC9 CLIX LVL · CC14/15 DRY L/R · CC20-25 Track vols
--   CC26 MIXDOWN · CC27 TEMPO · CC28 Expression · CC29/30 DRY pan
--   CC85-90 Track pans · CC102-108 Overdub (DUB) · CC115 Loop select 0-99
--   PC 0-99 loop select · PC 100-127 transport / buttons / mute
--
-- Bidirectional state (manual pp.32–37):
--   Wire 95000 MIDI OUT → Electra MIDI IN as well as Electra OUT → 95000 IN.
--   The 95000 does not transmit PC/CC button state (p.35). What it *does*
--   send in Internal Clock (IN) mode is realtime transport:
--     Start  — PLAY/RECORD begin, or NEW LOOP → Record-Ready
--     Stop   — idle
--     Clock  — continuous 24 PPQN at the unit tempo
--   Electra applies absolute GUI state from those messages, and also from
--   any PC/CC that arrives (THRU, external controller, merge). Local pad
--   presses still advance optimistically so the UI stays snappy.
--
-- EXT. CLOCK is 3-way (manual p.12–13, 32) — not USB vs DIN:
--   IN  LED off     = internal clock master (95000 sends Start/Stop/Clock)
--   XT  LED solid   = full external slave (Clock + Start/Stop/SPP)
--   BX  LED blinks  = beat-sync slave (Clock only; ignores Start)
--
-- Transport labels (Play / Pause / Stop + Record color):
--   Play pad labels next action: Play / Pause / Stop (95000 has no true
--   pause — Pause = idle). Record pad amber when idle, red while recording.
--
-- MIDI clock master (Modes page):
--   TEMPO fader (virtual 40–240 BPM) + Start/Stop MIDI Clock pad.
--   Electra emits 24 PPQN Clock + Start/Stop for XT/BX slave modes.
--   While Electra is clock master, remote Start/Stop/Clock are ignored
--   so our own outbound realtime is not mirrored back as device state.
--
-- Routing: Electra Mini TRS = Port 1 / MIDI IO. Lua sends on MIDI_IO.
-- ============================================================================

print("EHX 95000 Mini controller loaded")

local DEVICE_ID = 1
local WANTED_PORT = 1
local WANTED_CH = 1
local OUT = PORT_1
local CH = 1
local IFACE = (MIDI_IO ~= nil) and MIDI_IO or nil

-- Minimum gap between button-push messages (manual: >= 300 ms)
local MIN_BTN_MS = 320
local lastBtnMs = 0
local lastSentPc = -1
local lastSentMs = 0
local ECHO_MS = 80
-- Longer window for realtime Start/Stop we emit as clock master
local RT_ECHO_MS = 120
local lastSentStartMs = 0
local lastSentStopMs = 0

-- MIDI clock master state (Electra → 95000)
local PPQN = 24
local BPM_MIN, BPM_MAX = 40, 240
local bpm = 120
local clockRunning = false
local CLOCK_PAD_ID = 55
local LABEL_START = "Start MIDI Clock"
local LABEL_STOP  = "Stop MIDI Clock"

-- Incoming clock → BPM estimate when 95000 is master (IN mode)
local clockPulseCount = 0
local lastClockMs = 0
local clockBpmAccum = 0
local clockBpmSamples = 0

-- UI colors (24-bit RGB for Control:setColor)
local COL = {
    dim    = 0x94A3B8,
    rec    = 0xF97316, -- punch / accents
    recRed = 0xEF4444, -- Record while capturing / overdubbing
    play   = 0x22C55E,
    mix    = 0xF59E0B,
    fx     = 0xEC4899,
    loop   = 0x06B6D4,
    amber  = 0xFBBF24, -- Record idle / armed
    green  = 0x22C55E,
    pink   = 0xF472B6,
    cyan   = 0x22D3EE,
    orange = 0xFB923C,
    pause  = 0x4ADE80, -- Pause label while playing
    stop   = 0xF87171, -- Stop label while recording (PLAY exits to idle)
    trkOn  = 0x60A5FA, -- selected track pad
    trkOff = 0x3B82F6, -- unselected track pad
}

-- Control ids from generate.py
local ID = {
    reverse  = 45,
    mixdown  = 44,
    oct      = 50,
    punch    = 51,
    quantize = 52,
    extClock = 53,
    clockRun = 55,
    loop     = 40,
    tempo    = 54,
}

-- Play / Record pads: Transport page + soft keys on every page
local PLAY_IDS = { 20, 100, 200, 300, 400, 500 }
local REC_IDS  = { 21, 101, 201, 301, 401, 501 }

-- Track select pads (page 3)
local TRACK_IDS = { 30, 31, 32, 33, 34, 35 }

-- Transport (manual p.11–12). 95000 has no true Pause — idle is stop/pause.
-- Labels show the *next action* on the Play pad:
--   stopped/armed → "Play"
--   playing       → "Pause"
--   recording     → "Stop"   (PLAY from overdub/record → idle)
local TP_STOPPED   = "stopped"
local TP_PLAYING   = "playing"
local TP_RECORDING = "recording"
local TP_ARMED     = "armed"     -- NEW LOOP record-ready (REC LED blinks)
local transport    = TP_STOPPED

-- Absolute loop / track selection mirrored in the GUI
local loopIndex = 0
local activeTrack = 1 -- 1..6

-- When true, control function callbacks ignore MIDI (avoid re-send loops)
local applyFromMidi = false

local ctrlCache = {}

local function nowMs()
    local ok, t = pcall(function() return controller.uptime() end)
    if ok and type(t) == "number" then return t end
    return 0
end

local function syncMidiRoute()
    local dev = devices.get(DEVICE_ID)
    if not dev then
        OUT = PORT_1
        CH = WANTED_CH
        info.setText("95000 P1 ch1 (no dev)")
        return
    end

    pcall(function() dev:setPort(WANTED_PORT) end)
    pcall(function() dev:setChannel(WANTED_CH) end)

    local port = WANTED_PORT
    local okp, p = pcall(function() return dev:getPort() end)
    if okp and type(p) == "number" then
        port = p
    end
    OUT = (port == 2) and PORT_2 or PORT_1

    local okc, c = pcall(function() return dev:getChannel() end)
    if okc and type(c) == "number" and c >= 1 and c <= 16 then
        CH = c
    else
        CH = WANTED_CH
    end

    local ifaceName = (IFACE ~= nil) and "MIDI_IO" or "ALL"
    print(string.format("95000 MIDI -> %s PORT_%d ch %d", ifaceName, port, CH))
    info.setText(string.format("95000 P%d ch%d %s", port, CH, ifaceName))
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function pressed(value)
    if value == nil or value == "off" or value == false then
        return false
    end
    if type(value) == "number" then
        return value ~= 0
    end
    return true
end

local function getCtrl(id)
    if ctrlCache[id] then return ctrlCache[id] end
    local ok, c = pcall(function() return controls.get(id) end)
    if ok and c then
        ctrlCache[id] = c
    end
    return ctrlCache[id]
end

local function paintPad(id, name, color)
    local c = getCtrl(id)
    if not c then return end
    pcall(function() c:setName(name) end)
    pcall(function() c:setColor(color) end)
end

-- Update a control's MIDI/display value without re-entering our Lua send path.
-- parameterMap.set re-sends MIDI; that is intentional only when the mapped
-- parameter is the real 95000 CC (e.g. volumes). For dummy pad carriers we
-- still go through parameterMap so the on-screen value moves.
local function setParamUi(paramType, paramNumber, midiValue)
    applyFromMidi = true
    pcall(function()
        parameterMap.set(DEVICE_ID, paramType, paramNumber, midiValue)
    end)
    applyFromMidi = false
end

local function setControlValueUi(controlId, midiValue)
    local c = getCtrl(controlId)
    if not c then return end
    local ok, valueObj = pcall(function() return c:getValue("value") end)
    if not ok or not valueObj then return end
    local okm, msg = pcall(function() return valueObj:getMessage() end)
    if not okm or not msg then return end
    local okp, pnum = pcall(function() return msg:getParameterNumber() end)
    local okt, ptype = pcall(function() return msg:getType() end)
    if okp and okt and type(pnum) == "number" then
        setParamUi(ptype or PT_CC7, pnum, midiValue)
    end
end

local function sendCC(cc, value)
    if IFACE ~= nil then
        midi.sendControlChange(IFACE, OUT, CH, cc, value)
    else
        midi.sendControlChange(OUT, CH, cc, value)
    end
end

local function sendPC(program)
    if IFACE ~= nil then
        midi.sendProgramChange(IFACE, OUT, CH, program)
    else
        midi.sendProgramChange(OUT, CH, program)
    end
end

-- Realtime transport (channel-less). Prefer TRS MIDI_IO when available.
local function sendClockPulse()
    if IFACE ~= nil then
        pcall(function() midi.sendClock(IFACE, OUT) end)
    else
        pcall(function() midi.sendClock(OUT) end)
    end
end

local function sendStart()
    lastSentStartMs = nowMs()
    if IFACE ~= nil then
        pcall(function() midi.sendStart(IFACE, OUT) end)
    else
        pcall(function() midi.sendStart(OUT) end)
    end
end

local function sendStop()
    lastSentStopMs = nowMs()
    if IFACE ~= nil then
        pcall(function() midi.sendStop(IFACE, OUT) end)
    else
        pcall(function() midi.sendStop(OUT) end)
    end
end

local function applyBpm(newBpm)
    bpm = clamp(math.floor(newBpm + 0.5), BPM_MIN, BPM_MAX)
    pcall(function() timer.setBpm(bpm * PPQN) end)
end

local function setClockPadLabel(running)
    local label = running and LABEL_STOP or LABEL_START
    local color = running and COL.rec or COL.play
    paintPad(CLOCK_PAD_ID, label, color)
end

local function startClock()
    applyBpm(bpm)
    clockRunning = true
    pcall(function() timer.enable() end)
    sendStart()
    setClockPadLabel(true)
    info.setText(string.format("CLK %d ON", bpm))
end

local function stopClock()
    clockRunning = false
    sendStop()
    pcall(function() timer.disable() end)
    setClockPadLabel(false)
    info.setText(string.format("CLK %d OFF", bpm))
end

function timer.onTick()
    if clockRunning then
        sendClockPulse()
    end
end

-- Throttled button press via Program Change (PC 100-127).
-- Returns true if the message was sent.
local function pulsePC(pc, label)
    local t = nowMs()
    if t > 0 and (t - lastBtnMs) < MIN_BTN_MS then
        info.setText("wait…")
        return false
    end
    lastBtnMs = t
    lastSentPc = pc
    lastSentMs = t
    sendPC(pc)
    if label then
        info.setText(label)
    end
    return true
end

local function isOurEcho(pc)
    local t = nowMs()
    if lastSentPc ~= pc then return false end
    if t > 0 and lastSentMs > 0 and (t - lastSentMs) <= ECHO_MS then
        return true
    end
    -- uptime unavailable: still suppress one matching echo shortly after send
    if t == 0 and lastSentPc == pc then
        lastSentPc = -1
        return true
    end
    return false
end

local function isOurRealtimeEcho(kind)
    -- While we are the MIDI clock master, ignore all remote realtime so our
    -- Start/Stop/Clock are not mirrored as "device" transport changes.
    if clockRunning then return true end
    local t = nowMs()
    if t <= 0 then return false end
    if kind == "start" and lastSentStartMs > 0 and (t - lastSentStartMs) <= RT_ECHO_MS then
        return true
    end
    if kind == "stop" and lastSentStopMs > 0 and (t - lastSentStopMs) <= RT_ECHO_MS then
        return true
    end
    return false
end

local function recentLocalPc(pc, windowMs)
    local t = nowMs()
    if lastSentPc ~= pc then return false end
    if t <= 0 or lastSentMs <= 0 then return false end
    return (t - lastSentMs) <= (windowMs or 400)
end

-- ---------------------------------------------------------------------------
-- Toggle state (optimistic local + MIDI-in advance for press events)
-- ---------------------------------------------------------------------------

-- Binary: false=off, true=on
local bin = {
    reverse  = false,
    oct      = false,
    punch    = false,
    quantize = false,
}

-- EXT. CLOCK: 0=IN, 1=XT, 2=BX
local extMode = 0
-- MIXDOWN: 0=off, 1=normal, 2=constant-tempo
local mixMode = 0

local function applyBinaryUi(key)
    if key == "reverse" then
        if bin.reverse then
            paintPad(ID.reverse, "REV ON", COL.pink)
        else
            paintPad(ID.reverse, "REVERSE", COL.fx)
        end
    elseif key == "oct" then
        if bin.oct then
            paintPad(ID.oct, "OCT ON", COL.pink)
        else
            paintPad(ID.oct, "OCT", COL.fx)
        end
    elseif key == "punch" then
        if bin.punch then
            paintPad(ID.punch, "PUNCH ON", COL.orange)
        else
            paintPad(ID.punch, "PUNCH", COL.rec)
        end
    elseif key == "quantize" then
        if bin.quantize then
            paintPad(ID.quantize, "QNTZ ON", COL.cyan)
        else
            paintPad(ID.quantize, "QUANTIZE", COL.loop)
        end
    end
end

local function applyExtClockUi()
    if extMode == 0 then
        paintPad(ID.extClock, "EXT IN", COL.dim)
    elseif extMode == 1 then
        paintPad(ID.extClock, "EXT XT", COL.green)
    else
        paintPad(ID.extClock, "EXT BX", COL.amber)
    end
end

local function applyMixdownUi()
    if mixMode == 0 then
        paintPad(ID.mixdown, "MIXDOWN", COL.mix)
    elseif mixMode == 1 then
        paintPad(ID.mixdown, "MIX NORM", COL.orange)
    else
        paintPad(ID.mixdown, "MIX CT", COL.amber)
    end
end

local function paintAll(ids, name, color)
    for i = 1, #ids do
        paintPad(ids[i], name, color)
    end
end

-- Play pad = next action; Record pad = amber idle / red while armed or rec.
local function applyTransportUi()
    if transport == TP_PLAYING then
        paintAll(PLAY_IDS, "Pause", COL.pause)
    elseif transport == TP_RECORDING then
        paintAll(PLAY_IDS, "Stop", COL.stop)
    else
        -- stopped or armed
        paintAll(PLAY_IDS, "Play", COL.play)
    end

    if transport == TP_RECORDING then
        paintAll(REC_IDS, "Record", COL.recRed)
    elseif transport == TP_ARMED then
        -- Record-ready: still not capturing — amber, distinct from solid red
        paintAll(REC_IDS, "Record", COL.orange)
    else
        paintAll(REC_IDS, "Record", COL.amber)
    end
end

local function applyTrackUi()
    for i = 1, #TRACK_IDS do
        local name = string.format("TRK %d", i)
        local color = (i == activeTrack) and COL.trkOn or COL.trkOff
        paintPad(TRACK_IDS[i], name, color)
    end
end

local function applyLoopUi()
    setControlValueUi(ID.loop, loopIndex)
end

local function applyAllToggleUi()
    applyBinaryUi("reverse")
    applyBinaryUi("oct")
    applyBinaryUi("punch")
    applyBinaryUi("quantize")
    applyExtClockUi()
    applyMixdownUi()
    applyTransportUi()
    applyTrackUi()
    applyLoopUi()
    setClockPadLabel(clockRunning)
end

-- Absolute transport set (from device Start/Stop or local state machine).
local function setTransport(state, status)
    if transport == state then
        if status then info.setText(status) end
        return
    end
    transport = state
    applyTransportUi()
    if status then info.setText(status) end
end

-- Advance optimistic transport from PC 102/103/106 (no MIDI send).
local function advanceTransportFromPc(pc)
    if pc == 103 then
        -- PLAY footswitch
        if transport == TP_PLAYING or transport == TP_RECORDING then
            setTransport(TP_STOPPED, "Stop")
        else
            -- stopped or armed → playback
            setTransport(TP_PLAYING, "Play")
        end
        return true
    elseif pc == 102 then
        -- RECORD footswitch
        if transport == TP_RECORDING then
            -- Exit overdub → playback (manual)
            setTransport(TP_PLAYING, "Play")
        else
            -- idle / play / armed → record or overdub
            setTransport(TP_RECORDING, "Record")
        end
        return true
    elseif pc == 106 then
        -- NEW LOOP: enter/exit record-ready
        if transport == TP_ARMED then
            setTransport(TP_STOPPED, "Arm off")
        else
            setTransport(TP_ARMED, "Armed")
        end
        return true
    end
    return false
end

-- Absolute transport from device realtime Start (manual p.32).
-- Start is ambiguous (play / record / arm). Use recent local PC when we
-- initiated the action; otherwise apply sensible defaults from current state.
local function applyDeviceStart()
    if recentLocalPc(106, 500) then
        setTransport(TP_ARMED, "Armed")
        return
    end
    if recentLocalPc(102, 500) then
        setTransport(TP_RECORDING, "Record")
        return
    end
    if transport == TP_ARMED then
        -- External Start while record-ready → begin recording (manual p.32)
        setTransport(TP_RECORDING, "Record")
        return
    end
    if transport == TP_RECORDING then
        -- Already recording; keep red Record pad
        info.setText("Record")
        return
    end
    setTransport(TP_PLAYING, "Play")
end

local function applyDeviceStop()
    setTransport(TP_STOPPED, "Stop")
end

local function extLabel()
    if extMode == 0 then return "EXT IN (internal)" end
    if extMode == 1 then return "EXT XT (full slave)" end
    return "EXT BX (beat sync)"
end

local function mixLabel()
    if mixMode == 0 then return "MIXDOWN off" end
    if mixMode == 1 then return "MIX normal" end
    return "MIX CT"
end

-- Advance local state for a toggle PC (no MIDI send). Used after we send,
-- and when a remote PC/CC3 arrives (not our echo).
local function advanceToggleFromPc(pc)
    if pc == 107 then
        bin.reverse = not bin.reverse
        applyBinaryUi("reverse")
        info.setText(bin.reverse and "REV ON" or "REV OFF")
        return true
    elseif pc == 108 then
        bin.oct = not bin.oct
        applyBinaryUi("oct")
        info.setText(bin.oct and "OCT ON" or "OCT OFF")
        return true
    elseif pc == 117 then
        bin.punch = not bin.punch
        applyBinaryUi("punch")
        info.setText(bin.punch and "PUNCH ON" or "PUNCH OFF")
        return true
    elseif pc == 118 then
        bin.quantize = not bin.quantize
        applyBinaryUi("quantize")
        info.setText(bin.quantize and "QNTZ ON" or "QNTZ OFF")
        return true
    elseif pc == 127 then
        extMode = (extMode + 1) % 3
        applyExtClockUi()
        info.setText(extLabel())
        return true
    elseif pc == 116 then
        mixMode = (mixMode + 1) % 3
        applyMixdownUi()
        info.setText(mixLabel())
        return true
    end
    return false
end

-- Local pad press: send PC then advance UI state.
local function pressToggle(pc)
    if not pulsePC(pc) then return end
    advanceToggleFromPc(pc)
end

local function setLoopIndex(n, status)
    n = clamp(math.floor(n + 0.5), 0, 99)
    if loopIndex ~= n then
        loopIndex = n
        applyLoopUi()
    end
    if status then
        info.setText(status)
    else
        info.setText(string.format("Loop %02d", n))
    end
end

local function setActiveTrack(n, status)
    n = clamp(math.floor(n + 0.5), 1, 6)
    activeTrack = n
    applyTrackUi()
    if status then info.setText(status) end
end

-- Loading a loop on the unit often resets play state; keep GUI coherent.
local function onLoopChanged(n, status)
    setLoopIndex(n, status)
    -- Loop load typically lands in idle; prefer Stop unless we just armed.
    if transport ~= TP_ARMED then
        setTransport(TP_STOPPED, nil)
    end
end

-- ---------------------------------------------------------------------------
-- Transport / footswitches (PC)
-- Play pad cycles labels Play → Pause → Stop; Record is amber/red.
-- ---------------------------------------------------------------------------

function onPlayStop(valueObject, value)
    if applyFromMidi then return end
    if not pressed(value) then return end
    if not pulsePC(103) then return end
    advanceTransportFromPc(103)
end

function onRecord(valueObject, value)
    if applyFromMidi then return end
    if not pressed(value) then return end
    if not pulsePC(102) then return end
    advanceTransportFromPc(102)
end

function onUndo(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pulsePC(101, "UNDO") end
end

function onTrackFsw(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pulsePC(100, "TRACK FSW") end
end

function onLoopDown(valueObject, value)
    if applyFromMidi then return end
    if not pressed(value) then return end
    if not pulsePC(104) then return end
    onLoopChanged((loopIndex - 1) % 100, string.format("Loop %02d", (loopIndex - 1) % 100))
end

function onLoopUp(valueObject, value)
    if applyFromMidi then return end
    if not pressed(value) then return end
    if not pulsePC(105) then return end
    onLoopChanged((loopIndex + 1) % 100, string.format("Loop %02d", (loopIndex + 1) % 100))
end

function onNewLoop(valueObject, value)
    if applyFromMidi then return end
    if not pressed(value) then return end
    if not pulsePC(106) then return end
    advanceTransportFromPc(106)
end

function onReverse(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pressToggle(107) end
end

function onOct(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pressToggle(108) end
end

function onTap(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pulsePC(109, "TAP") end
end

function onTrack1(valueObject, value)
    if applyFromMidi then return end
    if not pressed(value) then return end
    if not pulsePC(110) then return end
    setActiveTrack(1, "TRACK 1")
end

function onTrack2(valueObject, value)
    if applyFromMidi then return end
    if not pressed(value) then return end
    if not pulsePC(111) then return end
    setActiveTrack(2, "TRACK 2")
end

function onTrack3(valueObject, value)
    if applyFromMidi then return end
    if not pressed(value) then return end
    if not pulsePC(112) then return end
    setActiveTrack(3, "TRACK 3")
end

function onTrack4(valueObject, value)
    if applyFromMidi then return end
    if not pressed(value) then return end
    if not pulsePC(113) then return end
    setActiveTrack(4, "TRACK 4")
end

function onTrack5(valueObject, value)
    if applyFromMidi then return end
    if not pressed(value) then return end
    if not pulsePC(114) then return end
    setActiveTrack(5, "TRACK 5")
end

function onTrack6(valueObject, value)
    if applyFromMidi then return end
    if not pressed(value) then return end
    if not pulsePC(115) then return end
    setActiveTrack(6, "TRACK 6")
end

function onMixdownBtn(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pressToggle(116) end
end

function onPunch(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pressToggle(117) end
end

function onQuantize(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pressToggle(118) end
end

function onPage(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pulsePC(119, "PAGE") end
end

function onExtClock(valueObject, value)
    -- Cycles 95000 IN → XT → BX. Does not start Electra's clock generator.
    if applyFromMidi then return end
    if pressed(value) then pressToggle(127) end
end

-- Dial Electra master tempo (virtual fader, 40–240 BPM). Live-updates the
-- clock generator while running; 95000 follows via MIDI Clock, not CC27.
function onTempo(valueObject, value)
    if applyFromMidi then return end
    applyBpm(value)
    if clockRunning then
        info.setText(string.format("CLK %d ON", bpm))
    else
        info.setText(string.format("BPM %d", bpm))
    end
end

-- Toggle MIDI clock master out (Start/Clock/Stop → 95000 MIDI IN).
function onClockRun(valueObject, value)
    if applyFromMidi then return end
    if not pressed(value) then return end
    if clockRunning then
        stopClock()
    else
        startClock()
    end
end

-- Mute/unmute tracks (PC 120-126) — device-side mute depends on current level;
-- we do not latch mute state here.
function onMute1(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pulsePC(120, "MUTE T1") end
end
function onMute2(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pulsePC(121, "MUTE T2") end
end
function onMute3(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pulsePC(122, "MUTE T3") end
end
function onMute4(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pulsePC(123, "MUTE T4") end
end
function onMute5(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pulsePC(124, "MUTE T5") end
end
function onMute6(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pulsePC(125, "MUTE T6") end
end
function onMuteMix(valueObject, value)
    if applyFromMidi then return end
    if pressed(value) then pulsePC(126, "MUTE MIX") end
end

-- Loop direct select (manual p.35-37):
--   PC 0-99  selects loop 00-99  (same channel path as LOOP UP/DN — reliable)
--   CC115 0-99 is the alternate continuous select path
function onLoopSelect(valueObject, value)
    if applyFromMidi then
        loopIndex = clamp(math.floor(value + 0.5), 0, 99)
        return
    end
    local n = clamp(math.floor(value + 0.5), 0, 99)
    loopIndex = n
    -- Tag as last-sent so MIDI THRU echoes of PC n / CC115 do not re-apply.
    lastSentPc = n
    lastSentMs = nowMs()
    sendPC(n)
    sendCC(115, n)
    -- Selecting a loop on the unit lands in idle; keep labels honest.
    if transport ~= TP_ARMED then
        setTransport(TP_STOPPED, nil)
    end
    info.setText(string.format("Loop %02d", n))
end

-- ---------------------------------------------------------------------------
-- MIDI IN — apply absolute GUI state from every valid 95000-related message.
--
-- Device-originated (95000 MIDI OUT, Internal Clock mode):
--   Start / Stop / Clock / (optional SPP)
--
-- Also handled if present (THRU, external controller, merge box):
--   PC 0–99 loop · PC 100–127 buttons · CC continuous map · CC3 button path
--
-- Suppress our own thru-echoes (EXT CLOCK modes enable MIDI THRU on 95000).
-- ---------------------------------------------------------------------------

local function channelMatches(channel)
    if type(channel) ~= "number" then return true end
    -- 0-based or 1-based channel reporting varies by firmware path
    if channel == CH or channel == (CH - 1) then return true end
    return false
end

-- Continuous CCs (volumes, pans, device TEMPO, DUB…) are bound in the JSON
-- message map. Electra firmware matches them on receive and updates faders
-- without retransmit — do not parameterMap.set them here or THRU will loop.

local function applyIncomingButton(pc)
    if type(pc) ~= "number" then return end
    if isOurEcho(pc) then return end

    -- Loop direct select
    if pc >= 0 and pc <= 99 then
        onLoopChanged(pc, string.format("Loop %02d", pc))
        return
    end

    -- Transport footswitches
    if pc == 102 or pc == 103 or pc == 106 then
        advanceTransportFromPc(pc)
        return
    end

    -- Loop step
    if pc == 104 then
        onLoopChanged((loopIndex - 1) % 100)
        return
    end
    if pc == 105 then
        onLoopChanged((loopIndex + 1) % 100)
        return
    end

    -- Track select
    if pc >= 110 and pc <= 115 then
        setActiveTrack(pc - 109, string.format("TRACK %d", pc - 109))
        return
    end

    -- Momentary / non-latched
    if pc == 100 then
        info.setText("TRACK FSW")
        return
    end
    if pc == 101 then
        info.setText("UNDO")
        return
    end
    if pc == 109 then
        info.setText("TAP")
        return
    end
    if pc == 119 then
        info.setText("PAGE")
        return
    end
    if pc >= 120 and pc <= 126 then
        local names = {
            [120] = "MUTE T1", [121] = "MUTE T2", [122] = "MUTE T3",
            [123] = "MUTE T4", [124] = "MUTE T5", [125] = "MUTE T6",
            [126] = "MUTE MIX",
        }
        info.setText(names[pc] or "MUTE")
        return
    end

    -- Latched toggles (press events only — device never reports absolute on/off)
    advanceToggleFromPc(pc)
end

function midi.onProgramChange(midiInput, channel, program)
    if not channelMatches(channel) then return end
    if type(program) ~= "number" then return end
    applyIncomingButton(program)
end

function midi.onControlChange(midiInput, channel, controllerNumber, value)
    if not channelMatches(channel) then return end
    if type(controllerNumber) ~= "number" or type(value) ~= "number" then return end

    -- CC3 button-press path (same data values as PC 100–127 / VALUE knob 1–3)
    if controllerNumber == 3 then
        if value >= 100 then
            applyIncomingButton(value)
        elseif value == 1 then
            info.setText("VALUE press")
        elseif value == 2 then
            info.setText("VALUE down")
        elseif value == 3 then
            info.setText("VALUE up")
        end
        return
    end

    -- Loop direct select (list control uses a dummy carrier, so update UI here)
    if controllerNumber == 115 then
        if isOurEcho(value) then return end -- same data as PC 0–99 after we send
        onLoopChanged(value)
        return
    end

    -- Loop step via CC113/114 (data 127)
    if controllerNumber == 113 and value == 127 then
        applyIncomingButton(104)
        return
    end
    if controllerNumber == 114 and value == 127 then
        applyIncomingButton(105)
        return
    end

    -- All other continuous CCs (7, 9, 14–15, 20–30, 85–90, 102–108, …) are
    -- applied by firmware message matching to bound faders. No Lua work.
end

-- Realtime transport from the 95000 (Internal Clock / IN mode master).
function midi.onStart(midiInput)
    if isOurRealtimeEcho("start") then return end
    applyDeviceStart()
end

function midi.onStop(midiInput)
    if isOurRealtimeEcho("stop") then return end
    applyDeviceStop()
end

function midi.onContinue(midiInput)
    if isOurRealtimeEcho("start") then return end
    -- Continue resumes playback from the current position.
    if transport == TP_STOPPED or transport == TP_ARMED then
        setTransport(TP_PLAYING, "Play")
    end
end

function midi.onSongPosition(midiInput, position)
    -- 95000 may emit SPP when quantize restarts a slave at beat 1.
    -- No dedicated GUI; show bar/beat-ish position in the status line.
    if type(position) == "number" then
        info.setText(string.format("SPP %d", position))
    end
end

function midi.onClock(midiInput)
    -- Ignore when we are generating clock (and any immediate echo).
    if clockRunning then return end

    local t = nowMs()
    clockPulseCount = clockPulseCount + 1

    if lastClockMs > 0 and t > lastClockMs then
        local dt = t - lastClockMs
        if dt > 5 and dt < 500 then
            -- 24 PPQN → BPM = 60000 / (dt_ms * 24) * 1 pulse = 2500 / dt
            local instant = 2500.0 / dt
            if instant >= BPM_MIN and instant <= BPM_MAX then
                clockBpmAccum = clockBpmAccum + instant
                clockBpmSamples = clockBpmSamples + 1
            end
        end
    end
    lastClockMs = t

    -- Update BPM estimate once per quarter note
    if clockPulseCount % PPQN == 0 and clockBpmSamples > 0 then
        local est = clockBpmAccum / clockBpmSamples
        clockBpmAccum = 0
        clockBpmSamples = 0
        applyBpm(est)
        setControlValueUi(ID.tempo, bpm)
        if transport == TP_PLAYING or transport == TP_RECORDING then
            info.setText(string.format("IN %d", bpm))
        end
    end
end

-- ---------------------------------------------------------------------------
-- Soft-key userFunctions (Assign Buttons backup)
-- pot1..pot4 → soft keys 2-5 when assigned
-- ---------------------------------------------------------------------------

function ufPlay()
    onPlayStop(nil, 127)
end
function ufRecord()
    onRecord(nil, 127)
end
function ufUndo()
    onUndo(nil, 127)
end
function ufTap()
    onTap(nil, 127)
end

preset.userFunctions = {
    pot1 = { call = ufPlay,   name = "Play",   close = false },
    pot2 = { call = ufRecord, name = "Record", close = false },
    pot3 = { call = ufUndo,   name = "UNDO",   close = false },
    pot4 = { call = ufTap,    name = "TAP",    close = false },
}

function preset.onLoad()
    syncMidiRoute()
    applyBpm(bpm)
    clockRunning = false
    pcall(function() timer.disable() end)
    -- Enable realtime MIDI receive (Start/Stop/Clock from 95000 MIDI OUT).
    pcall(function() transport.enable() end)
    -- Assume power-up defaults for latched toggles (device never reports them).
    bin.reverse = false
    bin.oct = false
    bin.punch = false
    bin.quantize = false
    extMode = 0
    mixMode = 0
    transport = TP_STOPPED
    loopIndex = 0
    activeTrack = 1
    clockPulseCount = 0
    lastClockMs = 0
    applyAllToggleUi()
end

function preset.onReady()
    syncMidiRoute()
    applyBpm(bpm)
    clockRunning = false
    pcall(function() timer.disable() end)
    pcall(function() transport.enable() end)
    applyAllToggleUi()
    info.setText(string.format("95000 ready P%d ch%d", WANTED_PORT, CH))
end
