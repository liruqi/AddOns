--[[
    NocaBridge v1.0.0  —  把游戏状态实时写给外部脚本（farm.py / questrun.py / voicecmd.py）

    写入（addon → 脚本）
      CustomData/noca_state.json   单行 UTF-8 JSON 快照（Nampower WriteCustomFile，先临时文件再改名，原子）
      Imports/noca_state.txt       兜底（Nampower/SuperWoW ExportFile；Nampower 不可用时降级）

    读取（脚本 → addon，可选反向通道，只做 ping/调频率/开关，不执行任何游戏操作）
      CustomData/noca_cmd.txt      每 250ms 轮询一次；单行 JSON：{"id":17,"op":"ping"}
        op = ping              心跳：快照 cmd 字段回 ack，并追加一条 pong 事件
             set               调参数：rate_in / rate_out / events_max（秒 / 条）
             dump              立刻写一次快照
             off / on          暂停 / 恢复写快照

    快照字段见 README「NocaBridge 插件与桥接协议」章节。Lua 5.0（1.12 客户端）语法：不用 #、不用 string.match。
]]

local ADDON      = "NocaBridge"
local VERSION    = "1.0.0"
local STATE_FILE = "noca_state.json"   -- CustomData/noca_state.json
local STATE_SW   = "noca_state"        -- Imports/noca_state.txt（ExportFile 自动补 .txt）
local CMD_FILE   = "noca_cmd.txt"      -- CustomData/noca_cmd.txt

local RATE_IN_DEF   = 0.10   -- 战斗中写快照间隔（秒）
local RATE_OUT_DEF  = 0.30   -- 脱战写快照间隔（秒）
local EVENTS_DEF    = 24     -- 快照里带最近多少条事件
local CMD_POLL_SEC  = 0.25   -- 轮询命令文件间隔
local MIN_WRITE_GAP = 0.03   -- 事件触发写快照的最小间隔（避免同一帧连写）
local MAPZONE_SEC   = 0.50   -- SetMapToCurrentZone 最短调用间隔
local HURT_LOG_SEC  = 0.05   -- 两次 player_hurt 事件最短间隔（防止同帧多次 UNIT_HEALTH 刷事件）

local PTYPE_NAME = { [0] = "mana", [1] = "rage", [2] = "focus", [3] = "energy" }
local FORM_NAME  = { [0] = "caster", [1] = "bear", [2] = "aquatic", [3] = "cat",
                     [4] = "travel", [5] = "moonkin", [6] = "tree" }

-- ---------------- 状态 ----------------
local seq = 0
local ev_seq = 0
local boot = nil
local started = false
local enabled = true
local pending = false

local cfg_rate_in  = RATE_IN_DEF
local cfg_rate_out = RATE_OUT_DEF
local cfg_events   = EVENTS_DEF

local events = {}
local cmd_ack = nil
local last_cmd_text = nil
local last_cmd_poll = 0
local last_write = 0
local last_mapzone_ts = 0
local last_hurt_emit = 0
local write_mode = nil      -- "np"（WriteCustomFile）/ "sw"（ExportFile）/ "none"
local write_err = 0

local prev_dead = 0
local prev_hp = 0
local prev_form = -1
local combat_t0 = 0

-- ---------------- JSON 工具 ----------------
local function num(v, dp)
  if type(v) ~= "number" then return "null" end
  if v ~= v then return "null" end            -- NaN
  dp = dp or 2
  local m = 10 ^ dp
  local r
  if v >= 0 then r = math.floor(v * m + 0.5) / m else r = -math.floor(-v * m + 0.5) / m end
  if r == 0 then r = 0 end                    -- -0.0 → 0
  return string.format("%." .. dp .. "f", r)
end

local function int(v)
  if type(v) ~= "number" then return "0" end
  if v ~= v then return "0" end
  return string.format("%d", math.floor(v + 0.5))
end

local function jstr(s)
  -- 逐字节转义：只处理 " \ 和 ASCII 控制字符；>=0x80 的 UTF-8 字节原样保留。
  -- （不能用 gsub("%c")：Windows C 运行时把 0x80-0x9F 也当控制字符，会把中文 UTF-8 字节换成 ?）
  if s == nil then return "null" end
  s = tostring(s)
  local out = {}
  local n = 0
  for i = 1, string.len(s) do
    local c = string.byte(s, i)
    if c == 34 then
      n = n + 1; out[n] = "\\\""
    elseif c == 92 then
      n = n + 1; out[n] = "\\\\"
    elseif c == 10 then
      n = n + 1; out[n] = "\\n"
    elseif c == 13 then
      n = n + 1; out[n] = "\\r"
    elseif c == 9 then
      n = n + 1; out[n] = "\\t"
    elseif c < 32 or c == 127 then
      n = n + 1; out[n] = "?"
    else
      n = n + 1; out[n] = string.sub(s, i, i)
    end
  end
  return "\"" .. table.concat(out) .. "\""
end

local function flag(v)
  if v == nil or v == false or v == 0 then return 0 end
  return 1
end

local function pflag(ok, v)
  if not ok or v == nil or v == false then return 0 end
  if type(v) == "number" then return (v ~= 0) and 1 or 0 end
  return 1
end

-- ---------------- 事件 ----------------
local function emit(name, extra)
  ev_seq = ev_seq + 1
  local s = '{"seq":' .. ev_seq .. ',"t":' .. num(GetTime(), 2) .. ',"e":"' .. name .. '"'
  if extra and extra ~= "" then s = s .. "," .. extra end
  s = s .. "}"
  table.insert(events, s)
  local n = table.getn(events)
  while n > cfg_events do
    table.remove(events, 1)
    n = n - 1
  end
  pending = true
end

local function unit_guid(unit)
  local ok, v
  if GetUnitGUID then
    ok, v = pcall(GetUnitGUID, unit)
    if ok and type(v) == "string" and v ~= "" then return v end
  end
  if UnitGUID then
    ok, v = pcall(UnitGUID, unit)
    if ok and type(v) == "string" and v ~= "" then return v end
  end
  return nil
end

-- ---------------- 取状态 ----------------
local function player_pos()
  local x, y, geo = 0, 0, 0
  local ok, px, py = pcall(GetPlayerMapPosition, "player")
  if ok and type(px) == "number" and type(py) == "number" and (px > 0 or py > 0) then
    x, y, geo = px * 100, py * 100, 1
  end
  if geo == 0 and SetMapToCurrentZone and (not (WorldMapFrame and WorldMapFrame:IsShown())) then
    local now = GetTime()
    if (now - last_mapzone_ts) >= MAPZONE_SEC then
      last_mapzone_ts = now
      pcall(SetMapToCurrentZone)
      ok, px, py = pcall(GetPlayerMapPosition, "player")
      if ok and type(px) == "number" and type(py) == "number" and (px > 0 or py > 0) then
        x, y, geo = px * 100, py * 100, 1
      end
    end
  end
  return x, y, geo
end

local function buffs_json()
  local out = {}
  local n = 0
  for i = 0, 31 do
    local tex = GetPlayerBuffTexture(i)
    if not tex then break end
    local left = 0
    local ok, lv = pcall(GetPlayerBuffTimeLeft, i)
    if ok and type(lv) == "number" then left = lv end
    local sid = 0
    if GetPlayerBuffID then
      local ok2, v = pcall(GetPlayerBuffID, i)
      if ok2 and type(v) == "number" and v > 0 then sid = v end
    end
    n = n + 1
    out[n] = '{"id":' .. int(sid) .. ',"tex":' .. jstr(tex) .. ',"left":' .. num(left, 1) .. '}'
  end
  return table.concat(out, ",")
end

local function build_state(t)
  seq = seq + 1

  -- caps
  local npv = ""
  if GetNampowerVersion then
    local ok, a, b, c = pcall(GetNampowerVersion)
    if ok and a then npv = tostring(a) .. "." .. tostring(b or 0) .. "." .. tostring(c or 0) end
  end
  local swv = ""
  if SUPERWOW_VERSION then swv = tostring(SUPERWOW_VERSION) end
  local caps = '{"np":' .. jstr(npv) .. ',"sw":' .. jstr(swv) .. ',"xp":' .. (UnitXP and 1 or 0) ..
    ',"wf":' .. jstr(write_mode or "") .. ',"err":' .. int(write_err) .. '}'

  -- player
  local pname = UnitName("player") or ""
  local ph = UnitHealth("player") or 0
  local phmax = UnitHealthMax("player") or 0
  local phpct = 0
  if phmax > 0 then phpct = ph * 100 / phmax end
  local ppow = UnitMana("player") or 0
  local ppowmax = UnitManaMax("player") or 0
  local pt = UnitPowerType("player")
  local ptype = "unknown"
  if pt ~= nil then ptype = PTYPE_NAME[pt] or "unknown" end
  local pform = GetShapeshiftForm() or 0
  local pform_name = FORM_NAME[pform] or ""
  local pcombat = flag(UnitAffectingCombat("player"))
  if pcombat == 1 and combat_t0 == 0 then combat_t0 = t end
  local pdied = flag(UnitIsDead("player"))
  local pghost = 0
  do
    local ok, v = pcall(UnitIsGhost, "player")
    if ok then pghost = flag(v) end
  end
  local pmoving = 0
  if PlayerIsMoving then
    local ok, v = pcall(PlayerIsMoving)
    if ok then pmoving = pflag(ok, v) end
  end
  local pmount, pmount_id = 0, 0
  if GetUnitField then
    local ok, v = pcall(GetUnitField, "player", "mountDisplayId")
    if ok and type(v) == "number" and v > 0 then
      pmount, pmount_id = 1, v
    end
  end
  local px, py, pgeo = player_pos()
  local zone = ""
  if GetRealZoneText then
    local ok, v = pcall(GetRealZoneText)
    if ok and type(v) == "string" then zone = v end
  end
  if zone == "" and GetZoneText then zone = GetZoneText() or "" end
  local subzone = GetSubZoneText() or ""
  local mapinfo = ""
  if GetMapInfo then
    local ok, v = pcall(GetMapInfo)
    if ok and type(v) == "string" then mapinfo = v end
  end
  local frad = 0
  if GetPlayerFacing then
    local ok, v = pcall(GetPlayerFacing)
    if ok and type(v) == "number" then frad = v end
  end
  local fdeg = math.mod(frad * 57.29577951, 360)

  local player = '{"name":' .. jstr(pname) ..
    ',"dead":' .. pdied .. ',"ghost":' .. pghost ..
    ',"hp":' .. int(ph) .. ',"hpmax":' .. int(phmax) .. ',"hp_pct":' .. num(phpct, 1) ..
    ',"power":' .. int(ppow) .. ',"powermax":' .. int(ppowmax) .. ',"ptype":' .. jstr(ptype) ..
    ',"lvl":' .. int(UnitLevel("player") or 0) ..
    ',"form":' .. int(pform) .. ',"form_name":' .. jstr(pform_name) ..
    ',"mounted":' .. pmount .. ',"mount_id":' .. int(pmount_id) ..
    ',"combat":' .. pcombat .. ',"combat_t0":' .. num(combat_t0, 2) ..
    ',"moving":' .. pmoving ..
    ',"x":' .. num(px, 2) .. ',"y":' .. num(py, 2) .. ',"geo":' .. pgeo ..
    ',"zone":' .. jstr(zone) .. ',"subzone":' .. jstr(subzone) .. ',"mapinfo":' .. jstr(mapinfo) ..
    ',"facing":' .. num(fdeg, 1) .. ',"facing_rad":' .. num(frad, 4) .. '}'

  -- target
  local target
  if UnitExists("target") then
    local tname = UnitName("target") or ""
    local th = UnitHealth("target") or 0
    local thmax = UnitHealthMax("target") or 0
    local thpct = 0
    if thmax > 0 then thpct = th * 100 / thmax end
    local tdead = flag(UnitIsDead("target"))
    local tcombat = flag(UnitAffectingCombat("target"))
    local tcan = 0
    do
      local ok, v = pcall(UnitCanAttack, "player", "target")
      if ok then tcan = flag(v) end
    end
    local tlvl = 0
    do
      local ok, v = pcall(UnitLevel, "target")
      if ok and type(v) == "number" then tlvl = v end
    end
    local tcls = ""
    do
      local ok, v = pcall(UnitCreatureType, "target")
      if ok and type(v) == "string" then tcls = v end
    end
    local tclass = ""
    do
      local ok, v = pcall(UnitClassification, "target")
      if ok and type(v) == "string" then tclass = v end
    end
    local tttme = 0
    do
      local ok, v = pcall(UnitIsUnit, "targettarget", "player")
      if ok then tttme = flag(v) end
    end
    local cp = 0
    if GetComboPoints then
      local ok, v = pcall(GetComboPoints, "target")
      if ok and type(v) == "number" then cp = v
      else
        local ok2, v2 = pcall(GetComboPoints)
        if ok2 and type(v2) == "number" then cp = v2 end
      end
    end
    local dist, melee, pbehind, tbehind = "null", "null", "null", "null"
    if UnitXP then
      local ok, d = pcall(UnitXP, "distanceBetween", "player", "target")
      if ok and type(d) == "number" then dist = num(d, 1) end
      local ok2, m = pcall(UnitXP, "distanceBetween", "player", "target", "meleeAutoAttack")
      if ok2 and type(m) == "number" then melee = int((m == 0) and 1 or 0) end
      local ok3, pb = pcall(UnitXP, "behind", "player", "target")
      if ok3 and pb ~= nil then pbehind = int(pflag(ok3, pb)) end
      local ok4, tb = pcall(UnitXP, "behind", "target", "player")
      if ok4 and tb ~= nil then tbehind = int(pflag(ok4, tb)) end
    end
    local g = unit_guid("target")
    target = '{"exists":1,"name":' .. jstr(tname) .. ',"guid":' .. jstr(g) ..
      ',"hp":' .. int(th) .. ',"hpmax":' .. int(thmax) .. ',"hp_pct":' .. num(thpct, 1) ..
      ',"dead":' .. tdead .. ',"combat":' .. tcombat .. ',"can_attack":' .. tcan ..
      ',"lvl":' .. int(tlvl) .. ',"cls":' .. jstr(tcls) .. ',"class":' .. jstr(tclass) ..
      ',"cp":' .. int(cp) .. ',"dist":' .. dist .. ',"melee":' .. melee ..
      ',"p_behind":' .. pbehind .. ',"t_behind":' .. tbehind .. ',"tt_is_me":' .. tttme .. '}'
  else
    target = '{"exists":0}'
  end

  -- loot
  local lopen, lcount = 0, 0
  if LootFrame and LootFrame:IsShown() then
    lopen = 1
    if GetNumLootItems then
      local ok, k = pcall(GetNumLootItems)
      if ok and type(k) == "number" then lcount = k end
    end
  end
  local loot = '{"open":' .. lopen .. ',"items":' .. int(lcount) .. '}'

  -- cmd ack
  local cmdstr = "null"
  if cmd_ack then
    cmdstr = '{"id":' .. (cmd_ack.id and int(cmd_ack.id) or "null") ..
      ',"ok":' .. int(cmd_ack.ok or 0) .. ',"op":' .. jstr(cmd_ack.op or "")
    if cmd_ack.err then cmdstr = cmdstr .. ',"err":' .. jstr(cmd_ack.err) end
    if cmd_ack.cap then cmdstr = cmdstr .. ',"cap":' .. int(cmd_ack.cap) end
    cmdstr = cmdstr .. '}'
  end

  local out = '{"v":1,"addon":"' .. ADDON .. '","ver":"' .. VERSION ..
    '","seq":' .. seq .. ',"boot":' .. jstr(boot or "") ..
    ',"t":' .. num(t, 2) .. ',"wall":' .. int(time()) ..
    ',"caps":' .. caps ..
    ',"player":' .. player ..
    ',"target":' .. target ..
    ',"loot":' .. loot ..
    ',"buffs":[' .. buffs_json() .. ']' ..
    ',"events":[' .. table.concat(events, ",") .. ']' ..
    ',"cmd":' .. cmdstr .. '}'
  return out
end

local function write_state(t)
  if (not write_mode) or (write_mode == "np" and not WriteCustomFile) or (write_mode == "sw" and not ExportFile) then
    if WriteCustomFile then write_mode = "np"
    elseif ExportFile then write_mode = "sw"
    else write_mode = "none" end
  end
  local payload = build_state(t)
  local ok = false
  if WriteCustomFile then
    local okc = pcall(WriteCustomFile, STATE_FILE, payload, "w")
    if okc then
      if CustomFileExists then
        local oke, ex = pcall(CustomFileExists, STATE_FILE)
        ok = oke and ex and true or false
      else
        ok = true
      end
      if ok then write_mode = "np" end
    end
  end
  if (not ok) and ExportFile then
    local oke = pcall(ExportFile, STATE_SW, payload)
    if oke then ok = true; write_mode = "sw" end
  end
  if not ok then
    write_err = write_err + 1
    write_mode = "none"
  end
  last_write = t
  pending = false
end

-- ---------------- 反向命令（Python → 插件） ----------------
local function get_str(text, key)
  local _, _, v = string.find(text, '"' .. key .. '"%s*:%s*"([^"]*)"')
  return v
end

local function get_num(text, key)
  local _, _, v = string.find(text, '"' .. key .. '"%s*:%s*(%-?[%d%.]+)')
  if v then return tonumber(v) end
  return nil
end

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

local function poll_cmd(t)
  if (t - last_cmd_poll) < CMD_POLL_SEC then return end
  last_cmd_poll = t
  if not ReadCustomFile then return end
  local ok, text = pcall(ReadCustomFile, CMD_FILE)
  if not ok or type(text) ~= "string" or text == "" then return end
  if text == last_cmd_text then return end
  last_cmd_text = text

  local id = get_num(text, "id")
  local op = get_str(text, "op") or ""
  if op == "ping" then
    cmd_ack = { id = id, ok = 1, op = "ping" }
    emit("pong", '"id":' .. (id and int(id) or "null"))
  elseif op == "set" then
    local ri = get_num(text, "rate_in")
    local ro = get_num(text, "rate_out")
    local em = get_num(text, "events_max")
    if ri then cfg_rate_in = clamp(ri, 0.03, 2.0) end
    if ro then cfg_rate_out = clamp(ro, 0.05, 5.0) end
    if em then cfg_events = math.floor(clamp(em, 4, 64)) end
    local en = table.getn(events)
    while en > cfg_events do
      table.remove(events, 1)
      en = en - 1
    end
    cmd_ack = { id = id, ok = 1, op = "set" }
    pending = true
  elseif op == "dump" then
    cmd_ack = { id = id, ok = 1, op = "dump" }
    cmd_ack.cap = 1
    pending = true
  elseif op == "off" then
    enabled = false
    cmd_ack = { id = id, ok = 1, op = "off" }
    pending = true
  elseif op == "on" then
    enabled = true
    cmd_ack = { id = id, ok = 1, op = "on" }
    pending = true
  else
    cmd_ack = { id = id, ok = 0, op = op, err = "unknown_op" }
    pending = true
  end
end

-- ---------------- 生命周期 ----------------
local function start()
  if started then return end
  started = true
  boot = tostring(time()) .. "-" .. tostring(math.floor(GetTime() * 1000))
  prev_dead = flag(UnitIsDead("player"))
  prev_hp = UnitHealth("player") or 0
  prev_form = GetShapeshiftForm() or 0
  combat_t0 = 0
  if UnitAffectingCombat("player") then combat_t0 = GetTime() end
  emit("hello", '"addon":"' .. ADDON .. '","ver":"' .. VERSION .. '"')
  write_state(GetTime())
end

local function on_update()
  if not started then return end
  local t = GetTime()
  poll_cmd(t)

  local dead = flag(UnitIsDead("player"))
  if dead ~= prev_dead then
    if dead == 1 then
      emit("player_dead")
    else
      emit("player_alive", '"hp":' .. int(UnitHealth("player") or 0))
    end
    prev_dead = dead
  end
  local form = GetShapeshiftForm() or 0
  if form ~= prev_form then
    prev_form = form
    emit("form_changed", '"form":' .. int(form) .. ',"name":' .. jstr(FORM_NAME[form] or ""))
  end

  if not enabled then
    if pending and (t - last_write) >= MIN_WRITE_GAP then
      -- 关掉写快照前的最后一次（ack/dump）
      write_state(t)
    end
    return
  end
  local interval = cfg_rate_out
  if UnitAffectingCombat("player") then interval = cfg_rate_in end
  if pending then
    if (t - last_write) >= MIN_WRITE_GAP then write_state(t) end
  elseif (t - last_write) >= interval then
    write_state(t)
  end
end

local function on_event()
  local ev = event or ""
  local a1 = arg1
  if ev == "PLAYER_ENTERING_WORLD" then
    last_mapzone_ts = 0
    start()
    emit("zone_changed", '"zone":' .. jstr((GetRealZoneText and GetRealZoneText()) or (GetZoneText and GetZoneText()) or ""))
  elseif ev == "PLAYER_REGEN_DISABLED" then
    combat_t0 = GetTime()
    emit("combat_start")
  elseif ev == "PLAYER_REGEN_ENABLED" then
    combat_t0 = 0
    emit("combat_end")
  elseif ev == "PLAYER_TARGET_CHANGED" then
    if UnitExists("target") then
      local g = unit_guid("target")
      emit("target_changed", '"exists":1,"name":' .. jstr(UnitName("target") or "") .. ',"guid":' .. jstr(g))
    else
      emit("target_changed", '"exists":0')
    end
  elseif ev == "UNIT_HEALTH" then
    if a1 == "player" then
      local hp = UnitHealth("player") or 0
      local now = GetTime()
      if prev_hp > 0 and hp < prev_hp then
        if (now - last_hurt_emit) >= HURT_LOG_SEC then
          last_hurt_emit = now
          emit("player_hurt", '"hp":' .. int(hp) .. ',"hpmax":' .. int(UnitHealthMax("player") or 0) ..
            ',"dmg":' .. int(prev_hp - hp))
        end
      end
      prev_hp = hp
    end
  elseif ev == "PLAYER_DEAD" then
    if prev_dead ~= 1 then
      prev_dead = 1
      emit("player_dead")
    end
  elseif ev == "PLAYER_ALIVE" then
    if prev_dead ~= 0 then
      prev_dead = 0
      emit("player_alive", '"hp":' .. int(UnitHealth("player") or 0))
    end
  elseif ev == "LOOT_OPENED" then
    emit("loot_opened")
  elseif ev == "LOOT_CLOSED" then
    emit("loot_closed")
  elseif ev == "ZONE_CHANGED" or ev == "ZONE_CHANGED_NEW_AREA" or ev == "ZONE_CHANGED_INDOORS" then
    last_mapzone_ts = 0
    local zone = (GetRealZoneText and GetRealZoneText()) or (GetZoneText and GetZoneText()) or ""
    emit("zone_changed", '"zone":' .. jstr(zone))
  end
end

-- ---------------- 注册 ----------------
local frame = CreateFrame("Frame", "NocaBridgeFrame", UIParent)
local function reg(ev)
  pcall(frame.RegisterEvent, frame, ev)
end
reg("PLAYER_ENTERING_WORLD")
reg("PLAYER_REGEN_DISABLED")
reg("PLAYER_REGEN_ENABLED")
reg("PLAYER_TARGET_CHANGED")
reg("UNIT_HEALTH")
reg("PLAYER_DEAD")
reg("PLAYER_ALIVE")
reg("LOOT_OPENED")
reg("LOOT_CLOSED")
reg("ZONE_CHANGED")
reg("ZONE_CHANGED_NEW_AREA")
reg("ZONE_CHANGED_INDOORS")
reg("UPDATE_SHAPESHIFT_FORM")
frame:SetScript("OnEvent", on_event)
frame:SetScript("OnUpdate", on_update)

-- ---------------- 调试命令 ----------------
SLASH_NOCABRIDGE1 = "/nocabridge"
SLASH_NOCABRIDGE2 = "/nb"
local function chat(msg)
  if DEFAULT_CHAT_FRAME and DEFAULT_CHAT_FRAME.AddMessage then
    DEFAULT_CHAT_FRAME:AddMessage("|cff33aaff[NocaBridge]|r " .. tostring(msg))
  end
end
SlashCmdList["NOCABRIDGE"] = function(msg)
  msg = string.lower(msg or "")
  if msg == "dump" then
    pending = true
    chat("立即写快照：seq=" .. seq .. " mode=" .. tostring(write_mode))
  elseif msg == "off" then
    enabled = false
    chat("已暂停写快照（/nb on 恢复）")
  elseif msg == "on" then
    enabled = true
    pending = true
    chat("已恢复写快照")
  elseif msg == "ping" then
    emit("pong", '"id":0')
    chat("pong（seq=" .. seq .. "）")
  else
    chat("v" .. VERSION .. " seq=" .. seq .. " 战斗=" .. flag(UnitAffectingCombat("player")) ..
      " 写=" .. tostring(write_mode) .. " 间隔=." .. num(cfg_rate_in, 2) .. "/" .. num(cfg_rate_out, 2) ..
      " 事件上限=" .. cfg_events .. " 错误=" .. write_err ..
      " | 命令：/nb status | dump | on | off | ping")
  end
end
