-- Keep hot-deployed runtime code self-contained when it runs in SchedulerRuntimeProvider.
-- Use bundled PluginInfo when available, with matching metadata for raw runtime hot deployment.
local FugSchedulerPluginInfo = PluginInfo or {
  BuildDate = "2026-11-18T09:46:58Z",
  BuildTimestamp = 1794995218
}

FugSchedulerWeekdays = FugSchedulerWeekdays or {
  {key = "Mon", label = "Monday", controlName = "WeekPatternMon"},
  {key = "Tue", label = "Tuesday", controlName = "WeekPatternTue"},
  {key = "Wed", label = "Wednesday", controlName = "WeekPatternWed"},
  {key = "Thu", label = "Thursday", controlName = "WeekPatternThu"},
  {key = "Fri", label = "Friday", controlName = "WeekPatternFri"},
  {key = "Sat", label = "Saturday", controlName = "WeekPatternSat"},
  {key = "Sun", label = "Sunday", controlName = "WeekPatternSun"}
}

-- Stop retained timers from a prior hot-loaded runtime before replacing its global table.
local PreviousFugSchedulerRuntime = FugSchedulerRuntime
if type(PreviousFugSchedulerRuntime) == "table" then
  if PreviousFugSchedulerRuntime.executionTimer then
    pcall(function() PreviousFugSchedulerRuntime.executionTimer:Stop() end)
  end
  for _, previousPlan in pairs(PreviousFugSchedulerRuntime.runtimePlans or {}) do
    if previousPlan.timer then pcall(function() previousPlan.timer:Stop() end) end
  end
end

-- Hold the latest aggregate runtime snapshot for internal and debug-runtime consumers.
FugSchedulerStatus = nil

-- Use normalized numeric severities for inexpensive destination threshold comparisons.
local LogLevel = {
  OFF = 0,
  ERROR = 3,
  INFO = 6,
  DEBUG = 7
}

FugSchedulerSlotRowsPerBank = FugSchedulerSlotRowsPerBank or 8

-- Keep persisted pause-mode IDs stable across UI choices, control pins, and runtime status.
local PauseModes = {
  Manual = {label = "Manual", abbreviation = "M"},
  NextEvent = {label = "Next Event", abbreviation = "NE"},
  Duration = {label = "Duration", abbreviation = "DUR"},
  UntilTime = {label = "Until Time", abbreviation = "UT"},
  ThroughDay = {label = "Through Day", abbreviation = "TD"}
}
local PauseModeOrder = {"Manual", "NextEvent", "Duration", "UntilTime", "ThroughDay"}

-- Resolve counted controls in both embedded-plugin and hot-deployed runtime environments.
countedControlName = countedControlName or function(baseName, index)
  return baseName .. " " .. tostring(index)
end
countedControl = countedControl or function(baseName, index)
  if not Controls then return nil end
  local collection = Controls[baseName]
  if type(collection) == "table" and collection[index] then return collection[index] end
  return Controls[countedControlName(baseName, index)]
end

local LogLevelLabels = {
  [LogLevel.OFF] = "Off",
  [LogLevel.ERROR] = "Error",
  [LogLevel.INFO] = "Info",
  [LogLevel.DEBUG] = "Debug"
}

FugSchedulerRuntime = {
  json = require("rapidjson"),
  actionsById = {},
  orderedActions = {},
  providerEnvironment = nil,
  activeSchedule = nil,
  scheduleWarnings = {},
  scheduleInitialized = false,
  selectedSchedulerId = nil,
  selectedSlotNumber = 1,
  slotBank = 1,
  resolutionResultsById = {},
  globalStatus = nil,
  writingScheduleData = false,
  updatingSchedulerEditor = false,
  updatingSlotControls = false,
  updatingInspectorControls = false,
  updatingPauseControls = false,
  updatingDayPatternEditor = false,
  updatingWeekPatternEditor = false,
  updatingOverrideEditor = false,
  updatingPreferences = false,
  updatingExecutionControl = false,
  updatingExecutionTestClock = false,
  updatingBackupControls = false,
  writingBackupCatalog = false,
  writingOneShotLedger = false,
  oneShotLedger = nil,
  oneShotReceiptIndex = {},
  pendingBackupAction = nil,
  backupEntries = {},
  backupCatalogueMaximum = 10,
  ignoredPreviousBackupCatalogue = false,
  backupFileEntries = {},
  selectedBackupFileId = nil,
  selectedBackupId = nil,
  backupsScanned = false,
  backupRefreshGeneration = 0,
  backupFileRefreshGeneration = 0,
  backupRootPath = "media/FugScheduler2000",
  backupDirectoryPath = "media/FugScheduler2000/backups",
  startupGeneration = tonumber(PreviousFugSchedulerRuntime and PreviousFugSchedulerRuntime.startupGeneration) or 0,
  overrideDateBuffer = nil,
  selectedDayPatternIds = {},
  selectedWeekPatternIds = {},
  selectedOverrideIds = {},
  selectedEventIds = {},
  selectedEventActionIndexes = {},
  runtimePlans = {},
  nextPlanGeneration = 0,
  executionPollSeconds = 1,
  normalEdgeMaxDelaySeconds = 90,
  maximumOneShotToleranceSeconds = 14400,
  oneShotLedgerRetentionSeconds = 14400,
  oneShotLedgerMaximumReceipts = 1024,
  occurrenceSafetyHorizonDays = 400,
  rollingFutureDateCount = 2,
  deferredRefreshGeneration = 0,
  deferredRefreshEventThreshold = 64,
  deferredRefreshActionThreshold = 64,
  editTransactionPending = false,
  lastExecutionMessage = "Master Enable is off",
  uuidCounter = 0,
  uuidSeeded = false
}

-- Return the live scheduling clock, with an emulator-only offset for deterministic discontinuity tests.
function FugSchedulerRuntime.executionNow()
  local now = os.time()
  if System and System.IsEmulating and Controls.ExecutionTestClockOffsetSeconds then
    local offset = math.floor(tonumber(Controls.ExecutionTestClockOffsetSeconds.Value) or 0)
    return now + offset
  end
  return now
end

-- Populate a scrollable ListBox mirror from the individual lines of a Text source.
function FugSchedulerRuntime.refreshLineViewer(viewerName, value)
  local viewer = Controls[viewerName]
  if not viewer then return end

  local lines = {}
  local source = tostring(value or "")
  for line in string.gmatch(source .. "\n", "(.-)\n") do table.insert(lines, line) end
  if #lines == 0 then table.insert(lines, "") end
  viewer.Choices = lines

  local current = viewer.String or ""
  local currentExists = false
  for _, line in ipairs(lines) do
    if line == current then currentExists = true break end
  end
  if not currentExists then viewer.String = lines[1] end
end

-- Set a Text control safely and refresh its scrollable viewer when one is declared.
function FugSchedulerRuntime.setText(name, value)
  local text = tostring(value)
  if Controls[name] then Controls[name].String = text end
  -- Only mirror bounded operator logs into ListBox choices. Large JSON controls are already
  -- readable Text controls or integration pins; splitting them into thousands of choices can
  -- exhaust the Q-SYS Lua execution budget during an editor transaction.
  local viewers = {
    DiagnosticLog = "DiagnosticLogViewer"
  }
  if viewers[name] then FugSchedulerRuntime.refreshLineViewer(viewers[name], text) end
end

-- Format a UTC Unix build timestamp in the Core or emulator's local timezone.
function FugSchedulerRuntime.formatBuildDate(timestamp)
  local numericTimestamp = tonumber(timestamp)
  if not numericTimestamp then return tostring(FugSchedulerPluginInfo.BuildDate or "Unknown") end

  local okParts, parts = pcall(os.date, "*t", numericTimestamp)
  local okMonth, month = pcall(os.date, "%B", numericTimestamp)
  if not okParts or type(parts) ~= "table" or not okMonth then
    return tostring(FugSchedulerPluginInfo.BuildDate or "Unknown")
  end

  return string.format(
    "%d %s %d %02d:%02d",
    parts.day,
    tostring(month),
    parts.year,
    parts.hour,
    parts.min
  )
end

-- Return the configured numeric threshold for one external logging destination.
function FugSchedulerRuntime.loggingLevel(controlName, fallback)
  local control = Controls[controlName]
  local selected = control and tonumber(FugSchedulerRuntime.choiceId(control.String)) or nil
  if LogLevelLabels[selected] then return selected end
  return fallback
end

-- Return whether one message severity passes a configured destination threshold.
function FugSchedulerRuntime.shouldLog(messageLevel, destinationLevel)
  return destinationLevel ~= LogLevel.OFF and messageLevel <= destinationLevel
end

-- Build the shared concise context used by every logging destination.
function FugSchedulerRuntime.formatLogContext(context)
  if type(context) ~= "table" then return "" end
  local parts = {}
  -- Add one available label/ID pair without requiring every context field.
  local function addEntity(kind, label, id)
    if label and label ~= "" and id and id ~= "" then
      table.insert(parts, string.format('%s "%s" [%s]', kind, tostring(label), tostring(id)))
    elseif label and label ~= "" then
      table.insert(parts, kind .. ' "' .. tostring(label) .. '"')
    elseif id and id ~= "" then
      table.insert(parts, kind .. " [" .. tostring(id) .. "]")
    end
  end
  addEntity("Scheduler", context.schedulerLabel, context.schedulerId)
  addEntity("Event", context.eventLabel, context.eventId)
  addEntity("Action", context.actionLabel, context.actionId)
  if context.actionIndex then table.insert(parts, "action=" .. tostring(context.actionIndex)) end
  if context.reason and context.reason ~= "" then table.insert(parts, "reason=" .. tostring(context.reason)) end
  return table.concat(parts, " | ")
end

-- Return the product and optional Code Name prefix needed in the shared Core Event Log.
function FugSchedulerRuntime.eventLogPrefix()
  local designator = ""
  local ok, value = pcall(function()
    return Properties and Properties.internal_designator and Properties.internal_designator.Value or ""
  end)
  if ok then designator = tostring(value or "") end
  if designator ~= "" then return "FugScheduler 2000 [" .. designator .. "] " end
  return "FugScheduler 2000 "
end

-- Append one complete line while retaining only the newest 12,000 diagnostic characters.
function FugSchedulerRuntime.appendDiagnostic(line)
  local control = Controls.DiagnosticLog
  if not control then return end

  local existing = control.String or ""
  if existing ~= "" then existing = existing .. "\n" end
  existing = existing .. tostring(line)
  if #existing > 12000 then
    local overflow = #existing - 12000
    local nextLine = string.find(existing, "\n", overflow + 1, true)
    existing = nextLine and string.sub(existing, nextLine + 1) or string.sub(existing, -12000)
  end
  control.String = existing
  FugSchedulerRuntime.refreshLineViewer("DiagnosticLogViewer", existing)
end

-- Route one normalized message to the bounded diagnostics, Debug Output, and Core Event Log.
function FugSchedulerRuntime.log(messageLevel, message, context)
  if not LogLevelLabels[messageLevel] or messageLevel == LogLevel.OFF then messageLevel = LogLevel.INFO end
  local levelName = string.upper(LogLevelLabels[messageLevel])
  local contextText = FugSchedulerRuntime.formatLogContext(context)
  local body = contextText ~= "" and (contextText .. " | " .. tostring(message)) or tostring(message)
  local shortMessage = "[" .. levelName .. "] " .. body
  FugSchedulerRuntime.appendDiagnostic(os.date("%Y-%m-%d %H:%M:%S") .. " " .. shortMessage)

  local debugLevel = FugSchedulerRuntime.loggingLevel("DebugLogLevel", LogLevel.INFO)
  if FugSchedulerRuntime.shouldLog(messageLevel, debugLevel) then print(shortMessage) end

  local eventLevel = FugSchedulerRuntime.loggingLevel("EventLogLevel", LogLevel.OFF)
  if FugSchedulerRuntime.shouldLog(messageLevel, eventLevel) then
    local eventMessage = FugSchedulerRuntime.eventLogPrefix() .. shortMessage
    if messageLevel == LogLevel.ERROR then
      pcall(function() Log.Error(eventMessage) end)
    else
      pcall(function() Log.Message(eventMessage) end)
    end
  end
end

-- Preserve the existing internal call boundary while routing through the centralized logger.
function FugSchedulerRuntime.logLine(message, messageLevel, context)
  FugSchedulerRuntime.log(messageLevel or LogLevel.INFO, message, context)
end

-- Return the design-time number of stable Scheduler Slot controls available at runtime.
function FugSchedulerRuntime.slotCount()
  local collection = Controls and Controls.SchedulerSlotDefinition or nil
  if type(collection) == "table" then return #collection end
  local count = 0
  while countedControl("SchedulerSlotDefinition", count + 1) do count = count + 1 end
  return math.max(1, count)
end

-- Return the sample Scheduler Definition library with every runnable slot unassigned.
function FugSchedulerRuntime.sampleSchedule()
  local slots = {}
  for slotNumber = 1, FugSchedulerRuntime.slotCount() do
    table.insert(slots, {
      slot = slotNumber,
      schedulerId = nil,
      enabled = false,
      paused = false,
      pauseMode = "Manual",
      pauseDurationMinutes = 60,
      pauseUntilTime = "",
      advancedOccurrence = nil
    })
  end
  return {
    schemaVersion = 2,
    revision = 1,
    schedulerSlots = slots,
    schedulers = {
      {
        id = "demo-scheduler",
        label = "Demo Scheduler",
        defaultWeekPatternId = "normal-week",
        dayPatterns = {
          {
            id = "standard-weekday",
            label = "Standard Weekday",
            events = {
              {id = "weekday-morning", label = "Morning", time = "09:00", actions = {{
                actionId = "Callback1", enabled = true, oneShot = false,
                fireOnStartup = true, fireOnResume = true, repeatSeconds = 300
              }}},
              {id = "weekday-afternoon", label = "Afternoon", time = "14:00", actions = {{actionId = "Callback2"}}},
              {id = "weekday-closing", label = "Closing", time = "22:00", actions = {{actionId = "Callback1"}, {actionId = "Callback2"}}}
            }
          },
          {
            id = "standard-weekend",
            label = "Standard Weekend",
            events = {
              {id = "weekend-opening", label = "Weekend Opening", time = "10:00", actions = {{actionId = "Callback1"}}},
              {id = "weekend-closing", label = "Weekend Closing", time = "20:00", actions = {{actionId = "Callback2"}}}
            }
          },
          {
            id = "holiday-weekday",
            label = "Holiday Weekday",
            events = {
              {id = "holiday-opening", label = "Holiday Opening", time = "11:00", actions = {{actionId = "Callback1"}}},
              {id = "holiday-closing", label = "Holiday Closing", time = "18:00", actions = {{actionId = "Callback2"}}}
            }
          },
          {
            id = "closed",
            label = "Closed",
            events = {
              {id = "closed-state", label = "Closed State", time = "00:00", actions = {{actionId = "Callback2"}}}
            }
          }
        },
        weekPatterns = {
          {
            id = "normal-week",
            label = "Normal Operating Week",
            days = {
              Mon = "standard-weekday", Tue = "standard-weekday", Wed = "standard-weekday",
              Thu = "standard-weekday", Fri = "standard-weekday",
              Sat = "standard-weekend", Sun = "standard-weekend"
            }
          },
          {
            id = "holiday-week",
            label = "Holiday Week",
            days = {
              Mon = "holiday-weekday", Tue = "holiday-weekday", Wed = "holiday-weekday",
              Thu = "holiday-weekday", Fri = "holiday-weekday",
              Sat = "standard-weekend", Sun = "standard-weekend"
            }
          }
        },
        overrides = {
          {
            id = "christmas-day",
            label = "Christmas Day Closure",
            type = "DayPattern",
            startDate = "2026-12-25",
            endDate = "2026-12-25",
            patternId = "closed",
            enabled = true
          },
          {
            id = "christmas-period",
            label = "Christmas Operations",
            type = "WeekPattern",
            startDate = "2026-12-21",
            endDate = "2027-01-03",
            patternId = "holiday-week",
            enabled = true
          }
        }
      },
      {
        id = "demo-announcements",
        label = "Demo Announcements",
        defaultWeekPatternId = "announcement-week",
        dayPatterns = {
          {
            id = "announcement-day",
            label = "Announcement Day",
            events = {
              {id = "opening-announcement", label = "Opening Announcement", time = "10:30", actions = {{
                actionId = "Callback2", enabled = true, oneShot = true,
                fireOnStartup = false, fireOnResume = false
              }}},
              {id = "closing-announcement", label = "Closing Announcement", time = "18:30", actions = {{
                actionId = "Callback1", enabled = true, oneShot = true,
                fireOnStartup = false, fireOnResume = false
              }}}
            }
          }
        },
        weekPatterns = {
          {
            id = "announcement-week",
            label = "Announcement Week",
            days = {
              Mon = "announcement-day", Tue = "announcement-day", Wed = "announcement-day",
              Thu = "announcement-day", Fri = "announcement-day",
              Sat = "announcement-day", Sun = "announcement-day"
            }
          }
        },
        overrides = {}
      }
    }
  }
end

-- Encode a Lua table as readable JSON, falling back to compact JSON if needed.
function FugSchedulerRuntime.encodeJson(value)
  local prettyOk, prettyValue = pcall(FugSchedulerRuntime.json.encode, value, {pretty = true})
  if prettyOk and prettyValue then return prettyValue end

  local compactOk, compactValue = pcall(FugSchedulerRuntime.json.encode, value)
  if compactOk and compactValue then return compactValue end
  return ""
end

-- Encode persisted machine-readable controls without pretty-print expansion.
function FugSchedulerRuntime.encodeCompactJson(value)
  local compactOk, compactValue = pcall(FugSchedulerRuntime.json.encode, value)
  if compactOk and compactValue then return compactValue end
  return ""
end

-- Deep-copy persisted configuration while omitting runtime-only keys prefixed with an underscore.
function FugSchedulerRuntime.copyPersisted(value)
  if type(value) ~= "table" then return value end

  local copy = {}
  local sourceMetatable = getmetatable(value)
  if type(sourceMetatable) == "table" then setmetatable(copy, sourceMetatable) end
  for key, item in pairs(value) do
    if type(key) ~= "string" or string.sub(key, 1, 1) ~= "_" then
      copy[FugSchedulerRuntime.copyPersisted(key)] = FugSchedulerRuntime.copyPersisted(item)
    end
  end
  return copy
end

-- Mark an empty Lua table with RapidJSON's array metatable.
function FugSchedulerRuntime.markJsonArray(value)
  if type(value) ~= "table" or next(value) ~= nil then return value end
  local decodeOk, emptyArray = pcall(FugSchedulerRuntime.json.decode, "[]")
  if decodeOk and type(emptyArray) == "table" then
    local arrayMetatable = getmetatable(emptyArray)
    if type(arrayMetatable) == "table" then setmetatable(value, arrayMetatable) end
  end
  return value
end

-- Mark schema collection fields so RapidJSON emits empty collections as [] rather than {}.
function FugSchedulerRuntime.normalizeScheduleArrays(root)
  FugSchedulerRuntime.markJsonArray(root.schedulerSlots)
  FugSchedulerRuntime.markJsonArray(root.schedulers)
  for _, scheduler in ipairs(root.schedulers or {}) do
    FugSchedulerRuntime.markJsonArray(scheduler.dayPatterns)
    FugSchedulerRuntime.markJsonArray(scheduler.weekPatterns)
    FugSchedulerRuntime.markJsonArray(scheduler.overrides)
    for _, dayPattern in ipairs(scheduler.dayPatterns or {}) do
      FugSchedulerRuntime.markJsonArray(dayPattern.events)
      for _, event in ipairs(dayPattern.events or {}) do
        FugSchedulerRuntime.markJsonArray(event.actions)
      end
    end
  end
  return root
end

-- Encode one structured ComboBox choice containing a display label and stable ID.
function FugSchedulerRuntime.encodeChoice(text, id)
  local encodeOk, encoded = pcall(FugSchedulerRuntime.json.encode, {Text = text, Id = id})
  if encodeOk and encoded then return encoded end
  return tostring(id or "")
end

-- Decode a structured ComboBox selection, accepting legacy plain-ID strings as a fallback.
function FugSchedulerRuntime.choiceId(value)
  if type(value) ~= "string" or value == "" then return nil end
  local decodeOk, decoded = pcall(FugSchedulerRuntime.json.decode, value)
  if decodeOk and type(decoded) == "table" and
      (type(decoded.Id) == "string" or type(decoded.Id) == "number") then
    return decoded.Id
  end
  return value
end

-- Generate a UUID-v4-shaped stable ID and retry if it already exists in the model.
function FugSchedulerRuntime.generateUuid(existing)
  if not FugSchedulerRuntime.uuidSeeded then
    local addressHex = string.match(tostring({}), "0x(%x+)")
    local addressValue = addressHex and tonumber(addressHex, 16) or 0
    math.randomseed((os.time() + addressValue) % 2147483647)
    math.random()
    math.random()
    FugSchedulerRuntime.uuidSeeded = true
  end

  while true do
    FugSchedulerRuntime.uuidCounter = FugSchedulerRuntime.uuidCounter + 1
    local uuid = string.gsub("xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx", "[xy]", function(character)
      local value = math.random(0, 15)
      if character == "y" then value = (value % 4) + 8 end
      return string.format("%x", value)
    end)
    if not existing[uuid] then return uuid end
  end
end

-- Return a new, immediately valid unassigned Scheduler Definition with one empty Day and Week Pattern.
function FugSchedulerRuntime.newScheduler(id, label)
  local dayPatternId = "default-day"
  local weekPatternId = "default-week"
  return {
    id = id,
    label = label or "New Scheduler Definition",
    defaultWeekPatternId = weekPatternId,
    dayPatterns = {
      {id = dayPatternId, label = "Default Day", events = {}}
    },
    weekPatterns = {
      {
        id = weekPatternId,
        label = "Default Week",
        days = {
          Mon = dayPatternId, Tue = dayPatternId, Wed = dayPatternId,
          Thu = dayPatternId, Fri = dayPatternId, Sat = dayPatternId, Sun = dayPatternId
        }
      }
    },
    overrides = {}
  }
end

-- Compile trusted Action Provider source in its own globals table with Q-SYS globals available by fallback.
function FugSchedulerRuntime.compileSource(source)
  local environment = {}
  environment._G = environment
  setmetatable(environment, {__index = _G})

  local chunk = nil
  local compileError = nil

  if type(load) == "function" then
    local callOk, compiled, loadError = pcall(load, source, "FugScheduler ActionSource", "t", environment)
    if not callOk then return nil, "load() failed: " .. tostring(compiled) end
    chunk = compiled
    compileError = loadError
  elseif type(loadstring) == "function" then
    local callOk, compiled, loadError = pcall(loadstring, source, "FugScheduler ActionSource")
    if not callOk then return nil, "loadstring() failed: " .. tostring(compiled) end
    chunk = compiled
    compileError = loadError
    if chunk and type(setfenv) == "function" then
      setfenv(chunk, environment)
    elseif chunk then
      return nil, "loadstring() is available, but setfenv() is unavailable"
    end
  else
    return nil, "Q-SYS runtime provides neither load() nor loadstring()"
  end

  if not chunk then return nil, "Compile error: " .. tostring(compileError) end

  local executed, runtimeError = pcall(chunk)
  if not executed then return nil, "Source error: " .. tostring(runtimeError) end

  return environment, nil
end

-- Validate the provider result and build an atomic Action Registry.
function FugSchedulerRuntime.buildRegistry(actionDefinitions)
  if type(actionDefinitions) ~= "table" then
    return nil, nil, "GetFugSchedulerActions() must return a table"
  end

  local actionsById = {}
  local orderedActions = {}

  for index, definition in ipairs(actionDefinitions) do
    if type(definition) ~= "table" then
      return nil, nil, "Action " .. index .. " must be a table"
    end

    local id = definition.id
    if type(id) ~= "string" or id == "" then
      return nil, nil, "Action " .. index .. " requires a non-empty string id"
    end
    if actionsById[id] then return nil, nil, "Duplicate Action ID: " .. id end
    if type(definition.callback) ~= "function" then
      return nil, nil, "Action " .. id .. " requires a callback function"
    end
    if definition.label ~= nil and type(definition.label) ~= "string" then
      return nil, nil, "Action " .. id .. " label must be a string"
    end

    local suppliedDefaults = type(definition.defaults) == "table" and definition.defaults or {}
    local enabledDefault = suppliedDefaults.enabled
    if enabledDefault == nil then enabledDefault = definition.enabledDefault end
    local oneShotDefault = suppliedDefaults.oneShot
    if oneShotDefault == nil then oneShotDefault = definition.oneShotDefault end
    local fireOnStartupDefault = suppliedDefaults.fireOnStartup
    if fireOnStartupDefault == nil then fireOnStartupDefault = definition.fireOnStartupDefault end
    local fireOnResumeDefault = suppliedDefaults.fireOnResume
    if fireOnResumeDefault == nil then fireOnResumeDefault = definition.fireOnResumeDefault end
    if fireOnResumeDefault == nil then fireOnResumeDefault = fireOnStartupDefault end
    local repeatSecondsDefault = suppliedDefaults.repeatSeconds
    if repeatSecondsDefault == nil then repeatSecondsDefault = definition.repeatSecondsDefault end

    if enabledDefault ~= nil and type(enabledDefault) ~= "boolean" then
      return nil, nil, "Action " .. id .. " enabled default must be Boolean"
    end
    if oneShotDefault ~= nil and type(oneShotDefault) ~= "boolean" then
      return nil, nil, "Action " .. id .. " oneShot default must be Boolean"
    end
    if fireOnStartupDefault ~= nil and type(fireOnStartupDefault) ~= "boolean" then
      return nil, nil, "Action " .. id .. " fireOnStartup default must be Boolean"
    end
    if fireOnResumeDefault ~= nil and type(fireOnResumeDefault) ~= "boolean" then
      return nil, nil, "Action " .. id .. " fireOnResume default must be Boolean"
    end
    if repeatSecondsDefault ~= nil and
        (type(repeatSecondsDefault) ~= "number" or repeatSecondsDefault <= 0 or repeatSecondsDefault % 1 ~= 0) then
      return nil, nil, "Action " .. id .. " repeatSeconds default must be a positive whole number"
    end
    if oneShotDefault == true and
        (fireOnStartupDefault == true or fireOnResumeDefault == true or repeatSecondsDefault ~= nil) then
      return nil, nil, "Action " .. id .. " one-shot defaults cannot restore or repeat"
    end

    local action = {
      id = id,
      label = definition.label or id,
      description = definition.description,
      callback = definition.callback,
      defaults = {
        enabled = enabledDefault ~= false,
        oneShot = oneShotDefault == true,
        fireOnStartup = fireOnStartupDefault == true,
        fireOnResume = fireOnResumeDefault == true,
        repeatSeconds = repeatSecondsDefault
      }
    }
    actionsById[id] = action
    table.insert(orderedActions, action)
  end

  if #orderedActions == 0 then return nil, nil, "GetFugSchedulerActions() returned no Actions" end
  return actionsById, orderedActions, nil
end

-- Update the Action selector after a valid registry has been installed.
function FugSchedulerRuntime.refreshActionChoices()
  if not Controls.ActionSelect then return end

  local choices = {}
  local structuredChoices = {}
  for _, action in ipairs(FugSchedulerRuntime.orderedActions) do
    table.insert(choices, action.id)
    table.insert(structuredChoices, {Text = action.label, Id = action.id})
  end

  local previous = Controls.ActionSelect.String or ""
  Controls.ActionSelect.Choices = choices
  Controls.ActionSelect.String = FugSchedulerRuntime.actionsById[previous] and previous or (choices[1] or "")

  if Controls.EventActionPicker then
    Controls.EventActionPicker.Choices = structuredChoices
  end
end

-- Compile ActionSource and replace the Action Registry only after complete validation succeeds.
function FugSchedulerRuntime.reloadActions()
  local source = Controls.ActionSource and Controls.ActionSource.String or ""
  if source == "" then
    FugSchedulerRuntime.setText("RegistryStatus", "Waiting for ActionSource text")
    FugSchedulerRuntime.setText("RegisteredActionCount", tostring(#FugSchedulerRuntime.orderedActions))
    return false
  end

  local environment, compileError = FugSchedulerRuntime.compileSource(source)
  if not environment then
    FugSchedulerRuntime.setText("RegistryStatus", compileError)
    FugSchedulerRuntime.logLine(compileError, LogLevel.ERROR)
    return false
  end

  local provider = environment.GetFugSchedulerActions
  if type(provider) ~= "function" then
    local message = "ActionSource must define GetFugSchedulerActions()"
    FugSchedulerRuntime.setText("RegistryStatus", message)
    FugSchedulerRuntime.logLine(message, LogLevel.ERROR)
    return false
  end

  local providerOk, actionDefinitions = pcall(provider)
  if not providerOk then
    local message = "Provider error: " .. tostring(actionDefinitions)
    FugSchedulerRuntime.setText("RegistryStatus", message)
    FugSchedulerRuntime.logLine(message, LogLevel.ERROR)
    return false
  end

  local actionsById, orderedActions, validationError = FugSchedulerRuntime.buildRegistry(actionDefinitions)
  if not actionsById then
    FugSchedulerRuntime.setText("RegistryStatus", validationError)
    FugSchedulerRuntime.logLine(validationError, LogLevel.ERROR)
    return false
  end

  FugSchedulerRuntime.actionsById = actionsById
  FugSchedulerRuntime.orderedActions = orderedActions
  FugSchedulerRuntime.providerEnvironment = environment
  FugSchedulerRuntime.refreshActionChoices()
  FugSchedulerRuntime.setText("RegistryStatus", "Loaded " .. #orderedActions .. " Actions")
  FugSchedulerRuntime.setText("RegisteredActionCount", tostring(#orderedActions))
  FugSchedulerRuntime.logLine("Loaded Action Registry with " .. #orderedActions .. " Actions.")

  if FugSchedulerRuntime.scheduleInitialized and Controls.ScheduleData and Controls.ScheduleData.String ~= "" then
    FugSchedulerRuntime.reloadSchedule()
  end
  return true
end

-- Invoke the selected Action without allowing callback failure to stop the plugin.
function FugSchedulerRuntime.testSelectedAction()
  local id = Controls.ActionSelect and Controls.ActionSelect.String or ""
  local action = FugSchedulerRuntime.actionsById[id]
  if not action then
    local message = "No registered Action selected"
    FugSchedulerRuntime.setText("RegistryStatus", message)
    FugSchedulerRuntime.logLine(message, LogLevel.ERROR)
    return
  end

  local context = {actionLabel = action.label, actionId = action.id, reason = "manual test"}
  local callbackOk, callbackError = pcall(action.callback)
  if callbackOk then
    local message = "Test succeeded: " .. action.label .. " [" .. action.id .. "]"
    FugSchedulerRuntime.setText("RegistryStatus", message)
    FugSchedulerRuntime.logLine("Manual Action test succeeded", LogLevel.INFO, context)
  else
    local message = "Callback error for " .. action.id .. ": " .. tostring(callbackError)
    FugSchedulerRuntime.setText("RegistryStatus", message)
    FugSchedulerRuntime.logLine("Manual Action test failed: " .. tostring(callbackError), LogLevel.ERROR, context)
  end
end

-- Parse and validate a YYYY-MM-DD date using Core-local calendar rules.
function FugSchedulerRuntime.parseDate(dateText)
  if type(dateText) ~= "string" then return nil, "date must be a string" end
  local year, month, day = string.match(dateText, "^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
  if not year then return nil, "expected YYYY-MM-DD" end

  year, month, day = tonumber(year), tonumber(month), tonumber(day)
  local timestamp = os.time({year = year, month = month, day = day, hour = 12, min = 0, sec = 0})
  if not timestamp or os.date("%Y-%m-%d", timestamp) ~= dateText then return nil, "invalid calendar date" end
  return timestamp, nil
end

-- Return the selected persistent date presentation preference, defaulting to ISO.
function FugSchedulerRuntime.dateFormatPreference()
  local value = Controls.DateFormatPreference and FugSchedulerRuntime.choiceId(Controls.DateFormatPreference.String) or nil
  if value == "DMY" or value == "MDY" or value == "ISO" then return value end
  return "ISO"
end

-- Return the global late-recovery window for the latest missed Event's one-shot Actions.
function FugSchedulerRuntime.oneShotToleranceSeconds()
  local value = Controls.OneShotLateToleranceSeconds and
    tonumber(Controls.OneShotLateToleranceSeconds.Value) or 0
  return math.max(0, math.min(FugSchedulerRuntime.maximumOneShotToleranceSeconds, math.floor(value or 0)))
end

-- Parse a preference-formatted date and return canonical ISO text plus its local-midday timestamp.
function FugSchedulerRuntime.parseDisplayDate(dateText, format)
  if type(dateText) ~= "string" then return nil, nil, "Invalid date" end
  dateText = string.match(dateText, "^%s*(.-)%s*$") or dateText
  local year, month, day
  if format == "DMY" then
    day, month, year = string.match(dateText, "^(%d%d?)/(%d%d?)/(%d%d%d%d)$")
  elseif format == "MDY" then
    month, day, year = string.match(dateText, "^(%d%d?)/(%d%d?)/(%d%d%d%d)$")
  else
    year, month, day = string.match(dateText, "^(%d%d%d%d)%-(%d%d?)%-(%d%d?)$")
  end
  if not year then return nil, nil, "Invalid date" end

  local canonical = string.format("%04d-%02d-%02d", tonumber(year), tonumber(month), tonumber(day))
  local timestamp, parseError = FugSchedulerRuntime.parseDate(canonical)
  if not timestamp then return nil, nil, parseError == "invalid calendar date" and "Invalid date" or tostring(parseError) end
  return canonical, timestamp, nil
end

-- Format one canonical ISO date for the selected entry/display preference.
function FugSchedulerRuntime.formatDisplayDate(dateText, format)
  local timestamp = FugSchedulerRuntime.parseDate(dateText)
  if not timestamp then return "" end
  if format == "DMY" then return os.date("%d/%m/%Y", timestamp) end
  if format == "MDY" then return os.date("%m/%d/%Y", timestamp) end
  return os.date("%Y-%m-%d", timestamp)
end

-- Format one canonical ISO date with fixed English names and Core-local calendar fields.
function FugSchedulerRuntime.formatLongDate(dateText)
  local timestamp = FugSchedulerRuntime.parseDate(dateText)
  if not timestamp then return "Invalid date" end
  local parts = os.date("*t", timestamp)
  local weekdays = {"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"}
  local months = {
    "January", "February", "March", "April", "May", "June",
    "July", "August", "September", "October", "November", "December"
  }
  return string.format("%s, %02d %s %04d", weekdays[parts.wday], parts.day, months[parts.month], parts.year)
end

-- Return whole calendar-day distance using local midday timestamps to limit DST ambiguity.
function FugSchedulerRuntime.calendarDayDifference(startDate, endDate)
  local startTimestamp = FugSchedulerRuntime.parseDate(startDate)
  local endTimestamp = FugSchedulerRuntime.parseDate(endDate)
  if not startTimestamp or not endTimestamp then return nil end
  local elapsedDays = os.difftime(endTimestamp, startTimestamp) / 86400
  if elapsedDays >= 0 then return math.floor(elapsedDays + 0.5) end
  return math.ceil(elapsedDays - 0.5)
end

-- Parse and validate an HH:MM Event time and return hour, minute, and normalized minutes.
function FugSchedulerRuntime.parseEventTime(timeText)
  if type(timeText) ~= "string" then return nil, nil, nil, "time must be a string" end
  local hour, minute = string.match(timeText, "^(%d%d):(%d%d)$")
  if not hour then return nil, nil, nil, "expected HH:MM" end

  hour, minute = tonumber(hour), tonumber(minute)
  if hour > 23 or minute > 59 then return nil, nil, nil, "time is outside 00:00-23:59" end
  return hour, minute, (hour * 60) + minute, nil
end

-- Parse a test timestamp in YYYY-MM-DD HH:MM form, or return the current time when blank.
function FugSchedulerRuntime.parseDateTime(dateTimeText)
  if dateTimeText == nil or dateTimeText == "" then return os.time(), nil end
  if type(dateTimeText) ~= "string" then return nil, "date/time must be a string" end

  local dateText, timeText = string.match(dateTimeText, "^(%d%d%d%d%-%d%d%-%d%d) (%d%d:%d%d)$")
  if not dateText then return nil, "expected YYYY-MM-DD HH:MM" end

  local dateTimestamp, dateError = FugSchedulerRuntime.parseDate(dateText)
  if not dateTimestamp then return nil, dateError end
  local hour, minute, _, timeError = FugSchedulerRuntime.parseEventTime(timeText)
  if timeError then return nil, timeError end

  local parts = os.date("*t", dateTimestamp)
  return os.time({year = parts.year, month = parts.month, day = parts.day, hour = hour, min = minute, sec = 0}), nil
end

-- Shift a YYYY-MM-DD calendar date by whole local days.
function FugSchedulerRuntime.shiftDate(dateText, dayOffset)
  local timestamp = FugSchedulerRuntime.parseDate(dateText)
  if not timestamp then return nil end
  local parts = os.date("*t", timestamp)
  parts.day = parts.day + dayOffset
  parts.hour, parts.min, parts.sec = 12, 0, 0
  return os.date("%Y-%m-%d", os.time(parts))
end

-- Return structured pause-mode choices in the fixed public order.
function FugSchedulerRuntime.pauseModeChoices()
  local choices = {}
  for _, modeId in ipairs(PauseModeOrder) do
    table.insert(choices, {Text = PauseModes[modeId].label, Id = modeId})
  end
  return choices
end

-- Return the compact legend used by Slot pause buttons.
function FugSchedulerRuntime.pauseModeAbbreviation(modeId)
  return PauseModes[modeId] and PauseModes[modeId].abbreviation or "M"
end

-- Format one Core-local timestamp for operator-facing pause status.
function FugSchedulerRuntime.formatPauseTimestamp(timestamp)
  timestamp = tonumber(timestamp)
  if not timestamp then return "N/A" end
  return os.date("%Y-%m-%d %H:%M:%S", timestamp)
end

-- Return a detached or live positioned plan suitable for resolving a pause target once.
function FugSchedulerRuntime.pauseResolverPlan(scheduler, now)
  local live = scheduler and FugSchedulerRuntime.runtimePlans[scheduler.id] or nil
  if live and live.initialized and live.lastObservedTimestamp then return live end
  if not scheduler then return nil end
  local plan = FugSchedulerRuntime.createRuntimePlan(scheduler, nil)
  FugSchedulerRuntime.positionPlanCursor(plan, now)
  return plan
end

-- Return the first occurrence on or after one calendar date without changing the live cursor.
function FugSchedulerRuntime.firstOccurrenceOnOrAfterDate(plan, minimumDate)
  if not plan or (plan.metrics.eventCount or 0) == 0 then return nil end
  for dayOffset = 0, FugSchedulerRuntime.occurrenceSafetyHorizonDays do
    local dateText = FugSchedulerRuntime.shiftDate(minimumDate, dayOffset)
    local entry = FugSchedulerRuntime.resolvePlanDate(plan, dateText)
    if entry.occurrences[1] then return entry.occurrences[1] end
  end
  return nil
end

-- Copy the stable fields needed to preserve and diagnose a pause target across restarts.
function FugSchedulerRuntime.pauseTargetSnapshot(occurrence)
  if not occurrence then return nil end
  return {
    timestamp = occurrence.timestamp,
    date = occurrence.date,
    time = occurrence.time,
    dayPatternId = occurrence.dayPatternId,
    eventId = occurrence.eventId,
    sequence = occurrence.sequence
  }
end

-- Resolve the configured target for a Next Event or Through Day pause.
function FugSchedulerRuntime.resolvePauseTarget(scheduler, modeId, now, notBeforeDate)
  local plan = FugSchedulerRuntime.pauseResolverPlan(scheduler, now)
  if not plan then return nil, "Scheduler runtime plan is unavailable" end
  local occurrence
  if modeId == "NextEvent" then
    occurrence = plan.nextOccurrence
    if not occurrence or occurrence.timestamp <= now then
      local detached = FugSchedulerRuntime.createRuntimePlan(scheduler, nil)
      FugSchedulerRuntime.positionPlanCursor(detached, now)
      occurrence = detached.nextOccurrence
    end
  elseif modeId == "ThroughDay" then
    occurrence = FugSchedulerRuntime.firstOccurrenceOnOrAfterDate(plan, notBeforeDate)
  end
  if not occurrence then return nil, "No eligible future Event was found within the search horizon" end
  return FugSchedulerRuntime.pauseTargetSnapshot(occurrence), nil
end

-- Build one complete active pause intent from a Slot's saved configuration.
function FugSchedulerRuntime.buildPauseIntent(slot, scheduler, now)
  local modeId = slot.pauseMode or "Manual"
  if not PauseModes[modeId] then return nil, "Unknown pause mode" end
  local intent = {mode = modeId, requestedAt = now}
  if modeId == "Duration" then
    local minutes = tonumber(slot.pauseDurationMinutes)
    if not minutes or minutes < 1 or minutes % 1 ~= 0 then return nil, "Duration must be a positive whole number of minutes" end
    intent.expiresAt = now + (minutes * 60)
  elseif modeId == "UntilTime" then
    local expiresAt, parseError = FugSchedulerRuntime.parseDateTime(slot.pauseUntilTime)
    if not expiresAt then return nil, "Until Time: " .. tostring(parseError) end
    if expiresAt <= now then return nil, "Until Time must be in the future" end
    intent.expiresAt = expiresAt
  elseif modeId == "NextEvent" then
    local target, targetError = FugSchedulerRuntime.resolvePauseTarget(scheduler, modeId, now)
    if not target then return nil, targetError end
    intent.target = target
  elseif modeId == "ThroughDay" then
    intent.notBeforeDate = FugSchedulerRuntime.shiftDate(os.date("%Y-%m-%d", now), 1)
    local target, targetError = FugSchedulerRuntime.resolvePauseTarget(scheduler, modeId, now, intent.notBeforeDate)
    if not target then return nil, targetError end
    intent.target = target
  end
  return intent, nil
end

-- Return the active pause target as concise operator-facing text.
function FugSchedulerRuntime.pauseTargetText(slot)
  local intent = slot and slot.pauseIntent or nil
  if not slot or not slot.paused or not intent then return "None" end
  if intent.mode == "Manual" then return "Manual resume" end
  if intent.mode == "Duration" or intent.mode == "UntilTime" then
    return FugSchedulerRuntime.formatPauseTimestamp(intent.expiresAt)
  end
  local target = intent.target
  if not target then return "Waiting for a future Event" end
  local scheduler = slot.schedulerId and FugSchedulerRuntime.activeSchedule and
    FugSchedulerRuntime.activeSchedule._schedulersById[slot.schedulerId] or nil
  local eventLabel = target.eventId
  if scheduler then
    for _, dayPattern in ipairs(scheduler.dayPatterns or {}) do
      local event = dayPattern._eventsById and dayPattern._eventsById[target.eventId] or nil
      if event then eventLabel = event.label break end
    end
  end
  return string.format("%s [%s %s]", tostring(eventLabel or "Event"), tostring(target.date or ""), tostring(target.time or ""))
end

-- Return a compact human-readable summary for one Slot pause pin and Inspector status.
function FugSchedulerRuntime.pauseStatusText(slot)
  if not slot or not slot.schedulerId then return "Unassigned" end
  local mode = PauseModes[slot.pauseMode] or PauseModes.Manual
  if not slot.paused then return "Ready — " .. mode.label end
  return "Paused — " .. mode.label
end

-- Describe the Slot and Master Enable gates independently from pause state.
function FugSchedulerRuntime.inspectorEnableStatus(slot, scheduler)
  if not slot or not scheduler then return "Unassigned" end
  if slot.enabled ~= true then return "Disabled — Slot Enable off" end
  if not FugSchedulerRuntime.automaticExecutionEnabled() then return "Inhibited — Master Enable off" end
  return "Enabled — Master Enable on"
end

-- Return the inclusive number of calendar dates in one valid canonical range.
function FugSchedulerRuntime.inclusiveRangeDays(startDate, endDate)
  local difference = FugSchedulerRuntime.calendarDayDifference(startDate, endDate)
  return difference and (difference + 1) or nil
end

-- Return true when two inclusive date ranges overlap.
function FugSchedulerRuntime.dateRangesOverlap(first, second)
  return first.startDate <= second.endDate and second.startDate <= first.endDate
end

-- Validate one Scheduler and build its private lookup indexes used by the resolver.
function FugSchedulerRuntime.validateScheduler(scheduler, schedulerIndex)
  local prefix = "Scheduler " .. schedulerIndex
  local warnings = {}
  local dayPatternsById = {}
  local weekPatternsById = {}
  local eventIds = {}
  local dayPatternLabels = {}
  local weekPatternLabels = {}

  if type(scheduler) ~= "table" then return nil, nil, prefix .. " must be an object" end
  if type(scheduler.id) ~= "string" or scheduler.id == "" then return nil, nil, prefix .. " requires a non-empty ID" end
  prefix = "Scheduler " .. scheduler.id
  if type(scheduler.dayPatterns) ~= "table" then return nil, nil, prefix .. " requires dayPatterns" end
  if type(scheduler.weekPatterns) ~= "table" then return nil, nil, prefix .. " requires weekPatterns" end
  if type(scheduler.overrides) ~= "table" then scheduler.overrides = {} end

  if type(scheduler.label) ~= "string" or scheduler.label == "" then
    return nil, nil, prefix .. " requires a non-empty label"
  end
  for dayIndex, dayPattern in ipairs(scheduler.dayPatterns) do
    if type(dayPattern) ~= "table" then return nil, nil, prefix .. " Day Pattern " .. dayIndex .. " must be an object" end
    if type(dayPattern.id) ~= "string" or dayPattern.id == "" then return nil, nil, prefix .. " Day Pattern " .. dayIndex .. " requires an ID" end
    if dayPatternsById[dayPattern.id] then return nil, nil, prefix .. " has duplicate Day Pattern ID: " .. dayPattern.id end
    if type(dayPattern.events) ~= "table" then return nil, nil, prefix .. " Day Pattern " .. dayPattern.id .. " requires Events" end
    if dayPattern.label == nil then dayPattern.label = dayPattern.id end
    if type(dayPattern.label) ~= "string" or dayPattern.label == "" then
      return nil, nil, prefix .. " Day Pattern " .. dayPattern.id .. " requires a non-empty label"
    end

    dayPatternLabels[dayPattern.label] = (dayPatternLabels[dayPattern.label] or 0) + 1
    if dayPatternLabels[dayPattern.label] == 2 then
      table.insert(warnings, prefix .. " has duplicate Day Pattern label: " .. dayPattern.label)
    end
    dayPattern._eventIds = {}
    dayPattern._eventsById = {}
    dayPatternsById[dayPattern.id] = dayPattern

    local times = {}
    for eventIndex, event in ipairs(dayPattern.events) do
      if type(event) ~= "table" then return nil, nil, prefix .. " Event " .. eventIndex .. " in " .. dayPattern.id .. " must be an object" end
      if type(event.id) ~= "string" or event.id == "" then return nil, nil, prefix .. " Event " .. eventIndex .. " in " .. dayPattern.id .. " requires an ID" end
      if eventIds[event.id] then return nil, nil, prefix .. " has duplicate Event ID: " .. event.id end
      eventIds[event.id] = true
      dayPattern._eventIds[event.id] = true
      dayPattern._eventsById[event.id] = event

      local _, _, minutes, timeError = FugSchedulerRuntime.parseEventTime(event.time)
      if timeError then return nil, nil, prefix .. " Event " .. event.id .. " has invalid time: " .. timeError end
      event._minutes = minutes
      event._order = eventIndex
      if event.label == nil then event.label = event.id end
      if type(event.label) ~= "string" or event.label == "" then
        return nil, nil, prefix .. " Event " .. event.id .. " requires a non-empty label"
      end
      if times[event.time] then table.insert(warnings, prefix .. " has duplicate Event time " .. event.time .. " in " .. dayPattern.id) end
      times[event.time] = true

      if type(event.actions) ~= "table" then event.actions = {} end
      if #event.actions == 0 then
        table.insert(warnings, prefix .. " Event " .. event.id .. " contains no Event Actions")
      else
        local assignedActionIds = {}
        for actionIndex, eventAction in ipairs(event.actions) do
          if type(eventAction) ~= "table" or type(eventAction.actionId) ~= "string" or eventAction.actionId == "" then
            return nil, nil, prefix .. " Event Action " .. actionIndex .. " in Event " .. event.id .. " requires an actionId"
          end
          if assignedActionIds[eventAction.actionId] then
            table.insert(warnings, prefix .. " Event " .. event.id .. " assigns Action " .. eventAction.actionId .. " more than once")
          end
          assignedActionIds[eventAction.actionId] = true
          if eventAction.enabled ~= nil and type(eventAction.enabled) ~= "boolean" then
            return nil, nil, prefix .. " Event Action " .. actionIndex .. " enabled must be Boolean"
          end
          if eventAction.oneShot ~= nil and type(eventAction.oneShot) ~= "boolean" then
            return nil, nil, prefix .. " Event Action " .. actionIndex .. " oneShot must be Boolean"
          end
          if eventAction.fireOnStartup ~= nil and type(eventAction.fireOnStartup) ~= "boolean" then
            return nil, nil, prefix .. " Event Action " .. actionIndex .. " fireOnStartup must be Boolean"
          end
          if eventAction.fireOnResume ~= nil and type(eventAction.fireOnResume) ~= "boolean" then
            return nil, nil, prefix .. " Event Action " .. actionIndex .. " fireOnResume must be Boolean"
          end
          if eventAction.repeatSeconds ~= nil and
              (type(eventAction.repeatSeconds) ~= "number" or eventAction.repeatSeconds <= 0 or eventAction.repeatSeconds % 1 ~= 0) then
            return nil, nil, prefix .. " Event Action " .. actionIndex .. " repeatSeconds must be a positive whole number"
          end

          eventAction.enabled = eventAction.enabled ~= false
          eventAction.oneShot = eventAction.oneShot == true
          eventAction.fireOnStartup = eventAction.fireOnStartup == true
          if eventAction.fireOnResume == nil then eventAction.fireOnResume = eventAction.fireOnStartup end
          eventAction.fireOnResume = eventAction.fireOnResume == true
          if eventAction.oneShot and
              (eventAction.fireOnStartup or eventAction.fireOnResume or eventAction.repeatSeconds ~= nil) then
            return nil, nil, prefix .. " Event Action " .. actionIndex .. " in Event " .. event.id ..
              " is one-shot and cannot restore or repeat"
          end
          if not FugSchedulerRuntime.actionsById[eventAction.actionId] then
            table.insert(warnings, prefix .. " Event " .. event.id .. " references unavailable Action " .. eventAction.actionId)
          end
        end
      end
    end
  end

  if next(dayPatternsById) == nil then return nil, nil, prefix .. " requires at least one Day Pattern" end

  for weekIndex, weekPattern in ipairs(scheduler.weekPatterns) do
    if type(weekPattern) ~= "table" then return nil, nil, prefix .. " Week Pattern " .. weekIndex .. " must be an object" end
    if type(weekPattern.id) ~= "string" or weekPattern.id == "" then return nil, nil, prefix .. " Week Pattern " .. weekIndex .. " requires an ID" end
    if weekPatternsById[weekPattern.id] then return nil, nil, prefix .. " has duplicate Week Pattern ID: " .. weekPattern.id end
    if type(weekPattern.days) ~= "table" then return nil, nil, prefix .. " Week Pattern " .. weekPattern.id .. " requires day assignments" end

    weekPattern.label = weekPattern.label or weekPattern.id
    if type(weekPattern.label) ~= "string" or weekPattern.label == "" then
      return nil, nil, prefix .. " Week Pattern " .. weekPattern.id .. " requires a non-empty label"
    end
    weekPatternLabels[weekPattern.label] = (weekPatternLabels[weekPattern.label] or 0) + 1
    if weekPatternLabels[weekPattern.label] == 2 then
      table.insert(warnings, prefix .. " has duplicate Week Pattern label: " .. weekPattern.label)
    end
    weekPatternsById[weekPattern.id] = weekPattern
    for _, weekday in ipairs(FugSchedulerWeekdays) do
      local dayPatternId = weekPattern.days[weekday.key]
      if type(dayPatternId) ~= "string" or not dayPatternsById[dayPatternId] then
        return nil, nil, prefix .. " Week Pattern " .. weekPattern.id .. " has invalid " .. weekday.key .. " Day Pattern"
      end
    end
  end

  if not weekPatternsById[scheduler.defaultWeekPatternId] then
    return nil, nil, prefix .. " Default Week Pattern does not exist: " .. tostring(scheduler.defaultWeekPatternId)
  end

  local overrideIds = {}
  local overrideLabels = {}
  for overrideIndex, override in ipairs(scheduler.overrides) do
    if type(override) ~= "table" then return nil, nil, prefix .. " Override " .. overrideIndex .. " must be an object" end
    if type(override.id) ~= "string" or override.id == "" then return nil, nil, prefix .. " Override " .. overrideIndex .. " requires an ID" end
    if overrideIds[override.id] then return nil, nil, prefix .. " has duplicate Override ID: " .. override.id end
    overrideIds[override.id] = true
    override.label = override.label or override.id
    if type(override.label) ~= "string" or override.label == "" then
      return nil, nil, prefix .. " Override " .. override.id .. " requires a non-empty label"
    end
    overrideLabels[override.label] = (overrideLabels[override.label] or 0) + 1
    if overrideLabels[override.label] == 2 then
      table.insert(warnings, prefix .. " has duplicate Override label: " .. override.label)
    end
    override.enabled = override.enabled ~= false

    local _, startError = FugSchedulerRuntime.parseDate(override.startDate)
    if startError then return nil, nil, prefix .. " Override " .. override.id .. " start date: " .. startError end
    local _, endError = FugSchedulerRuntime.parseDate(override.endDate)
    if endError then return nil, nil, prefix .. " Override " .. override.id .. " end date: " .. endError end
    if override.startDate > override.endDate then return nil, nil, prefix .. " Override " .. override.id .. " starts after it ends" end

    if override.type == "DayPattern" then
      if not dayPatternsById[override.patternId] then return nil, nil, prefix .. " Override " .. override.id .. " references a missing Day Pattern" end
    elseif override.type == "WeekPattern" then
      if not weekPatternsById[override.patternId] then return nil, nil, prefix .. " Override " .. override.id .. " references a missing Week Pattern" end
    else
      return nil, nil, prefix .. " Override " .. override.id .. " type must be DayPattern or WeekPattern"
    end
  end

  for firstIndex = 1, #scheduler.overrides do
    local first = scheduler.overrides[firstIndex]
    if first.enabled ~= false then
      for secondIndex = firstIndex + 1, #scheduler.overrides do
        local second = scheduler.overrides[secondIndex]
        if second.enabled ~= false and first.type == second.type and FugSchedulerRuntime.dateRangesOverlap(first, second) then
          table.insert(warnings, prefix .. " has overlapping " .. first.type .. " Overrides: " .. first.id .. " and " .. second.id)
        end
      end
    end
  end

  scheduler._dayPatternsById = dayPatternsById
  scheduler._weekPatternsById = weekPatternsById
  return scheduler, warnings, nil
end

-- Validate the multi-Scheduler root and build stable ID lookup indexes for runtime use.
function FugSchedulerRuntime.validateSchedule(root)
  if type(root) ~= "table" then return nil, nil, "ScheduleData must decode to an object" end
  if root.schemaVersion ~= 2 then return nil, nil, "ScheduleData schemaVersion must be 2" end
  if type(root.schedulers) ~= "table" or #root.schedulers == 0 then
    return nil, nil, "ScheduleData requires at least one Scheduler Definition"
  end
  if type(root.schedulerSlots) ~= "table" then return nil, nil, "ScheduleData requires schedulerSlots" end

  local warnings = {}
  local schedulersById = {}
  for schedulerIndex, scheduler in ipairs(root.schedulers) do
    local validatedScheduler, schedulerWarnings, schedulerError = FugSchedulerRuntime.validateScheduler(scheduler, schedulerIndex)
    if not validatedScheduler then return nil, nil, schedulerError end
    if schedulersById[validatedScheduler.id] then return nil, nil, "Duplicate Scheduler ID: " .. validatedScheduler.id end
    schedulersById[validatedScheduler.id] = validatedScheduler
    for _, warning in ipairs(schedulerWarnings) do table.insert(warnings, warning) end
  end

  local expectedSlotCount = FugSchedulerRuntime.slotCount()
  if #root.schedulerSlots > expectedSlotCount then
    for slotIndex = expectedSlotCount + 1, #root.schedulerSlots do
      if root.schedulerSlots[slotIndex] and root.schedulerSlots[slotIndex].schedulerId then
        return nil, nil, "Reduce Scheduler Slot Count only after unassigning slots above the new limit"
      end
    end
    while #root.schedulerSlots > expectedSlotCount do table.remove(root.schedulerSlots) end
  end
  while #root.schedulerSlots < expectedSlotCount do
    local slotNumber = #root.schedulerSlots + 1
    table.insert(root.schedulerSlots, {
      slot = slotNumber,
      schedulerId = nil,
      enabled = false,
      paused = false,
      pauseMode = "Manual",
      pauseDurationMinutes = 60,
      pauseUntilTime = "",
      advancedOccurrence = nil
    })
  end
  local slotsByNumber, assignedSchedulerIds = {}, {}
  for slotIndex, slot in ipairs(root.schedulerSlots) do
    if type(slot) ~= "table" then return nil, nil, "Scheduler Slot " .. slotIndex .. " must be an object" end
    if slot.slot ~= slotIndex then return nil, nil, "Scheduler Slot entries must be ordered and numbered from 1" end
    slot.pauseMode = slot.pauseMode or "Manual"
    if not PauseModes[slot.pauseMode] then
      return nil, nil, "Scheduler Slot " .. slotIndex .. " has invalid pauseMode"
    end
    slot.pauseDurationMinutes = tonumber(slot.pauseDurationMinutes) or 60
    if slot.pauseDurationMinutes < 1 or slot.pauseDurationMinutes > 525600 or
        slot.pauseDurationMinutes % 1 ~= 0 then
      return nil, nil, "Scheduler Slot " .. slotIndex .. " pauseDurationMinutes must be a whole number from 1 to 525600"
    end
    slot.pauseUntilTime = type(slot.pauseUntilTime) == "string" and slot.pauseUntilTime or ""
    if slot.pauseIntent ~= nil and type(slot.pauseIntent) ~= "table" then
      return nil, nil, "Scheduler Slot " .. slotIndex .. " pauseIntent must be an object"
    end
    if slot.advancedOccurrence ~= nil then
      local advanced = slot.advancedOccurrence
      if type(advanced) ~= "table" or not tonumber(advanced.timestamp) or
          type(advanced.date) ~= "string" or type(advanced.dayPatternId) ~= "string" or
          type(advanced.eventId) ~= "string" or not tonumber(advanced.sequence) then
        return nil, nil, "Scheduler Slot " .. slotIndex .. " advancedOccurrence is invalid"
      end
      advanced.timestamp = tonumber(advanced.timestamp)
      advanced.sequence = tonumber(advanced.sequence)
      advanced.advancedAt = tonumber(advanced.advancedAt) or advanced.timestamp
    end
    if slot.schedulerId ~= nil and slot.schedulerId ~= "" then
      if type(slot.schedulerId) ~= "string" or not schedulersById[slot.schedulerId] then
        return nil, nil, "Scheduler Slot " .. slotIndex .. " references a missing Scheduler Definition"
      end
      if assignedSchedulerIds[slot.schedulerId] then
        return nil, nil, "Scheduler Definition " .. slot.schedulerId .. " is assigned to more than one slot"
      end
      assignedSchedulerIds[slot.schedulerId] = slotIndex
      local scheduler = schedulersById[slot.schedulerId]
      scheduler._slotNumber = slotIndex
      scheduler._enabled = slot.enabled == true
      scheduler._paused = slot.paused == true
      scheduler._pauseSlot = slot
      if slot.paused then
        slot.pauseIntent = slot.pauseIntent or {mode = "Manual", requestedAt = os.time()}
        slot.pauseIntent.mode = PauseModes[slot.pauseIntent.mode] and slot.pauseIntent.mode or slot.pauseMode
        slot.pauseIntent.requestedAt = tonumber(slot.pauseIntent.requestedAt) or os.time()
        if slot.pauseIntent.mode ~= slot.pauseMode then slot.pauseIntent.mode = slot.pauseMode end
        if slot.pauseIntent.mode == "Duration" then
          slot.pauseIntent.expiresAt = tonumber(slot.pauseIntent.expiresAt) or
            (slot.pauseIntent.requestedAt + (slot.pauseDurationMinutes * 60))
        elseif slot.pauseIntent.mode == "UntilTime" then
          local configuredExpiry = FugSchedulerRuntime.parseDateTime(slot.pauseUntilTime)
          slot.pauseIntent.expiresAt = tonumber(slot.pauseIntent.expiresAt) or configuredExpiry
          if not slot.pauseIntent.expiresAt then
            return nil, nil, "Scheduler Slot " .. slotIndex .. " active Until Time pause has no valid expiry"
          end
        elseif slot.pauseIntent.mode == "ThroughDay" then
          slot.pauseIntent.notBeforeDate = slot.pauseIntent.notBeforeDate or
            FugSchedulerRuntime.shiftDate(os.date("%Y-%m-%d", slot.pauseIntent.requestedAt), 1)
        end
      else
        slot.pauseIntent = nil
      end
    else
      slot.schedulerId = nil
      slot.enabled = false
      slot.paused = false
      slot.pauseIntent = nil
      slot.advancedOccurrence = nil
    end
    slot.enabled = slot.enabled == true
    slot.paused = slot.paused == true
    slotsByNumber[slotIndex] = slot
  end

  root.revision = tonumber(root.revision) or 1
  root._schedulersById = schedulersById
  root._slotsByNumber = slotsByNumber
  root._assignedSlotBySchedulerId = assignedSchedulerIds
  return root, warnings, nil
end

-- Resolve the Day Pattern and resolution source for one calendar date.
function FugSchedulerRuntime.resolveDayPattern(scheduler, dateText)
  local dateTimestamp = FugSchedulerRuntime.parseDate(dateText)
  local weekday = os.date("%a", dateTimestamp)

  for _, override in ipairs(scheduler.overrides) do
    if override.enabled ~= false and override.type == "DayPattern" and dateText >= override.startDate and dateText <= override.endDate then
      return scheduler._dayPatternsById[override.patternId], "Day Override: " .. override.label, {
        type = "DayPatternOverride", id = override.id, label = override.label
      }
    end
  end

  for _, override in ipairs(scheduler.overrides) do
    if override.enabled ~= false and override.type == "WeekPattern" and dateText >= override.startDate and dateText <= override.endDate then
      local weekPattern = scheduler._weekPatternsById[override.patternId]
      return scheduler._dayPatternsById[weekPattern.days[weekday]], "Week Override: " .. override.label, {
        type = "WeekPatternOverride", id = override.id, label = override.label, weekPatternId = weekPattern.id
      }
    end
  end

  local weekPattern = scheduler._weekPatternsById[scheduler.defaultWeekPatternId]
  return scheduler._dayPatternsById[weekPattern.days[weekday]], "Default Week Pattern: " .. weekPattern.label, {
    type = "DefaultWeekPattern", id = weekPattern.id, label = weekPattern.label
  }
end

-- Build an absolute Core-local timestamp for one Event on one date.
function FugSchedulerRuntime.eventTimestamp(dateText, timeText)
  local dateTimestamp = FugSchedulerRuntime.parseDate(dateText)
  local dateParts = os.date("*t", dateTimestamp)
  local hour, minute = FugSchedulerRuntime.parseEventTime(timeText)
  return os.time({year = dateParts.year, month = dateParts.month, day = dateParts.day, hour = hour, min = minute, sec = 0})
end

-- Compare persisted model fragments while ignoring runtime-only underscore keys.
function FugSchedulerRuntime.persistedEqual(first, second)
  if type(first) ~= type(second) then return false end
  if type(first) ~= "table" then return first == second end
  for key, value in pairs(first) do
    if type(key) ~= "string" or string.sub(key, 1, 1) ~= "_" then
      if not FugSchedulerRuntime.persistedEqual(value, second[key]) then return false end
    end
  end
  for key in pairs(second) do
    if (type(key) ~= "string" or string.sub(key, 1, 1) ~= "_") and first[key] == nil then return false end
  end
  return true
end

-- Compile each Day Pattern once into stable chronological Event order.
function FugSchedulerRuntime.compileSchedulerEvents(scheduler)
  local compiled = {}
  local eventCount, actionCount = 0, 0
  for _, dayPattern in ipairs(scheduler.dayPatterns or {}) do
    local rows = {}
    for persistedOrder, event in ipairs(dayPattern.events or {}) do
      table.insert(rows, {
        event = event,
        minutes = event._minutes,
        persistedOrder = persistedOrder
      })
      eventCount = eventCount + 1
      actionCount = actionCount + #(event.actions or {})
    end
    table.sort(rows, function(first, second)
      if first.minutes == second.minutes then return first.persistedOrder < second.persistedOrder end
      return first.minutes < second.minutes
    end)
    compiled[dayPattern.id] = rows
  end
  return compiled, eventCount, actionCount
end

-- Create a runtime-only Scheduler plan; callers decide whether to attach a timer.
function FugSchedulerRuntime.createRuntimePlan(scheduler, configurationRevision)
  local started = Timer.Now()
  FugSchedulerRuntime.nextPlanGeneration = FugSchedulerRuntime.nextPlanGeneration + 1
  local compiledEvents, eventCount, actionCount = FugSchedulerRuntime.compileSchedulerEvents(scheduler)
  local plan = {
    schedulerId = scheduler.id,
    slotNumber = scheduler._slotNumber,
    scheduler = scheduler,
    configurationRevision = configurationRevision,
    generation = FugSchedulerRuntime.nextPlanGeneration,
    compiledEventsByDayPatternId = compiledEvents,
    dateCache = {},
    windowDates = {},
    occurrences = {},
    previousIndex = nil,
    currentIndex = nil,
    nextIndex = nil,
    previousOccurrence = nil,
    currentOccurrence = nil,
    nextOccurrence = nil,
    initialized = false,
    lastObservedTimestamp = nil,
    activeOccurrenceKey = nil,
    activeOccurrence = nil,
    repeatDeadlines = {},
    lastEnabled = nil,
    lastPaused = nil,
    lastAutomaticEnabled = nil,
    lastTransitionReason = "Not initialised",
    lastCallbackResult = "None",
    timer = nil,
    timerPhaseSeconds = nil,
    timerPhasePending = false,
    lastPollElapsedTime = nil,
    forwardSearchLimitDate = nil,
    advanceClearPending = false,
    metrics = {
      schedulerCount = 1,
      eventCount = eventCount,
      actionCount = actionCount,
      pollCount = 0,
      totalPollDuration = 0,
      maximumPollDuration = 0,
      delayedPollCount = 0,
      planRebuildDuration = 0
    }
  }
  plan.metrics.planRebuildDuration = math.max(0, Timer.Now() - started)
  return plan
end

-- Resolve and cache one local date, including its already-ordered Event occurrences.
function FugSchedulerRuntime.resolvePlanDate(plan, dateText)
  local cached = plan.dateCache[dateText]
  if cached then return cached end
  local dayPattern, source, rule = FugSchedulerRuntime.resolveDayPattern(plan.scheduler, dateText)
  local occurrences = {}
  for _, compiled in ipairs(plan.compiledEventsByDayPatternId[dayPattern.id] or {}) do
    table.insert(occurrences, {
      timestamp = FugSchedulerRuntime.eventTimestamp(dateText, compiled.event.time),
      date = dateText,
      time = compiled.event.time,
      event = compiled.event,
      eventId = compiled.event.id,
      dayPattern = dayPattern,
      dayPatternId = dayPattern.id,
      sequence = compiled.persistedOrder
    })
  end
  cached = {
    date = dateText,
    dayPattern = dayPattern,
    resolutionSource = source,
    resolutionRule = rule,
    occurrences = occurrences
  }
  plan.dateCache[dateText] = cached
  return cached
end

-- Refresh authoritative Previous/Current/Next references from the current index.
function FugSchedulerRuntime.refreshPlanCursor(plan)
  local count = #plan.occurrences
  local currentIndex = plan.currentIndex
  plan.previousIndex = currentIndex and currentIndex > 1 and (currentIndex - 1) or nil
  plan.nextIndex = currentIndex and currentIndex < count and (currentIndex + 1) or (not currentIndex and count > 0 and 1 or nil)
  plan.previousOccurrence = plan.previousIndex and plan.occurrences[plan.previousIndex] or nil
  plan.currentOccurrence = currentIndex and plan.occurrences[currentIndex] or nil
  plan.nextOccurrence = plan.nextIndex and plan.occurrences[plan.nextIndex] or nil
end

-- Rebuild the small ordered occurrence window around an arbitrary timestamp.
function FugSchedulerRuntime.positionPlanCursor(plan, timestamp)
  local targetDate = os.date("%Y-%m-%d", timestamp)
  if (plan.metrics.eventCount or 0) == 0 then
    FugSchedulerRuntime.resolvePlanDate(plan, targetDate)
    plan.windowDates = {targetDate}
    plan.occurrences = {}
    plan.currentIndex = nil
    plan.forwardSearchLimitDate = FugSchedulerRuntime.shiftDate(targetDate, FugSchedulerRuntime.occurrenceSafetyHorizonDays)
    FugSchedulerRuntime.refreshPlanCursor(plan)
    return nil
  end
  local horizon = FugSchedulerRuntime.occurrenceSafetyHorizonDays
  local minimumOffset, maximumOffset = 0, 0
  local priorCount, nextFound = 0, false

  for offset = 0, -horizon, -1 do
    local entry = FugSchedulerRuntime.resolvePlanDate(plan, FugSchedulerRuntime.shiftDate(targetDate, offset))
    for _, occurrence in ipairs(entry.occurrences) do
      if occurrence.timestamp <= timestamp then priorCount = priorCount + 1 end
    end
    minimumOffset = offset
    if priorCount >= 2 then break end
  end

  for offset = 0, horizon do
    local entry = FugSchedulerRuntime.resolvePlanDate(plan, FugSchedulerRuntime.shiftDate(targetDate, offset))
    for _, occurrence in ipairs(entry.occurrences) do
      if occurrence.timestamp > timestamp then nextFound = true break end
    end
    maximumOffset = offset
    if nextFound then
      maximumOffset = math.min(horizon, offset + FugSchedulerRuntime.rollingFutureDateCount)
      break
    end
  end

  plan.windowDates = {}
  plan.occurrences = {}
  for offset = minimumOffset, maximumOffset do
    local dateText = FugSchedulerRuntime.shiftDate(targetDate, offset)
    local entry = FugSchedulerRuntime.resolvePlanDate(plan, dateText)
    table.insert(plan.windowDates, dateText)
    for _, occurrence in ipairs(entry.occurrences) do table.insert(plan.occurrences, occurrence) end
  end

  plan.currentIndex = nil
  for index, occurrence in ipairs(plan.occurrences) do
    if occurrence.timestamp <= timestamp then plan.currentIndex = index else break end
  end
  FugSchedulerRuntime.refreshPlanCursor(plan)
  plan.forwardSearchLimitDate = not plan.nextOccurrence and plan.windowDates[#plan.windowDates] or nil
  return plan.currentOccurrence
end

-- Append dates incrementally until a future occurrence is available or the 400-day safety horizon is reached.
function FugSchedulerRuntime.extendPlanForward(plan)
  if (plan.metrics.eventCount or 0) == 0 then return end
  local lastDate = plan.windowDates[#plan.windowDates] or os.date("%Y-%m-%d", plan.lastObservedTimestamp or os.time())
  if plan.forwardSearchLimitDate and lastDate >= plan.forwardSearchLimitDate then return end
  local appended = 0
  while not plan.nextOccurrence and appended < FugSchedulerRuntime.occurrenceSafetyHorizonDays do
    lastDate = FugSchedulerRuntime.shiftDate(lastDate, 1)
    local entry = FugSchedulerRuntime.resolvePlanDate(plan, lastDate)
    table.insert(plan.windowDates, lastDate)
    for _, occurrence in ipairs(entry.occurrences) do table.insert(plan.occurrences, occurrence) end
    appended = appended + 1
    FugSchedulerRuntime.refreshPlanCursor(plan)
  end
  if plan.nextOccurrence then
    plan.forwardSearchLimitDate = nil
    for _ = 1, FugSchedulerRuntime.rollingFutureDateCount do
      lastDate = FugSchedulerRuntime.shiftDate(lastDate, 1)
      local entry = FugSchedulerRuntime.resolvePlanDate(plan, lastDate)
      table.insert(plan.windowDates, lastDate)
      for _, occurrence in ipairs(entry.occurrences) do table.insert(plan.occurrences, occurrence) end
    end
    FugSchedulerRuntime.refreshPlanCursor(plan)
  else
    plan.forwardSearchLimitDate = lastDate
  end
end

-- Drop obsolete occurrence history while retaining the authoritative Previous occurrence.
function FugSchedulerRuntime.trimPlanWindow(plan)
  local keepFrom = plan.previousIndex or plan.currentIndex or 1
  if keepFrom <= 1 then return end
  local trimmed = {}
  for index = keepFrom, #plan.occurrences do table.insert(trimmed, plan.occurrences[index]) end
  plan.occurrences = trimmed
  plan.currentIndex = plan.currentIndex and (plan.currentIndex - keepFrom + 1) or nil

  local firstDate = trimmed[1] and trimmed[1].date or nil
  if firstDate then
    local dates = {}
    for _, dateText in ipairs(plan.windowDates) do
      if dateText >= firstDate then table.insert(dates, dateText) end
    end
    plan.windowDates = dates
    for dateText in pairs(plan.dateCache) do
      if dateText < firstDate then plan.dateCache[dateText] = nil end
    end
  end
  FugSchedulerRuntime.refreshPlanCursor(plan)
end

-- Advance the cached cursor and return all genuinely crossed occurrences in order.
function FugSchedulerRuntime.advancePlanCursor(plan, fromTimestamp, toTimestamp)
  local crossed = {}
  if not plan.nextOccurrence and plan.forwardSearchLimitDate and
      os.date("%Y-%m-%d", toTimestamp) >= plan.forwardSearchLimitDate then
    plan.forwardSearchLimitDate = nil
  end
  if not plan.nextOccurrence then FugSchedulerRuntime.extendPlanForward(plan) end
  while plan.nextOccurrence and plan.nextOccurrence.timestamp <= toTimestamp do
    local occurrence = plan.nextOccurrence
    if occurrence.timestamp > fromTimestamp then table.insert(crossed, occurrence) end
    plan.currentIndex = plan.nextIndex
    FugSchedulerRuntime.refreshPlanCursor(plan)
    if not plan.nextOccurrence then FugSchedulerRuntime.extendPlanForward(plan) end
  end
  FugSchedulerRuntime.trimPlanWindow(plan)
  return crossed
end

-- Build a resolver result from one positioned plan without changing live execution state.
function FugSchedulerRuntime.planResolutionResult(plan, timestamp)
  local targetDate = os.date("%Y-%m-%d", timestamp)
  local dateEntry = FugSchedulerRuntime.resolvePlanDate(plan, targetDate)
  return {
    timestamp = timestamp,
    targetDate = targetDate,
    resolvedDayPattern = dateEntry.dayPattern,
    resolutionSource = dateEntry.resolutionSource,
    resolutionRule = dateEntry.resolutionRule,
    previous = plan.previousOccurrence,
    current = plan.currentOccurrence,
    next = plan.nextOccurrence
  }
end

-- Resolve an arbitrary timestamp incrementally without mutating the live Scheduler cursor.
function FugSchedulerRuntime.resolveAt(scheduler, timestamp)
  local plan = FugSchedulerRuntime.createRuntimePlan(scheduler, nil)
  FugSchedulerRuntime.positionPlanCursor(plan, timestamp)
  return FugSchedulerRuntime.planResolutionResult(plan, timestamp)
end

-- Format an Event occurrence for compact status display.
function FugSchedulerRuntime.formatEvent(item)
  if not item then return "None" end
  return item.event.label .. " [" .. item.date .. " " .. item.time .. "]"
end

-- Format one Event Action as a concise label and execution-type summary.
function FugSchedulerRuntime.formatEventAction(eventAction)
  local action = FugSchedulerRuntime.actionsById[eventAction.actionId]
  local label = action and action.label or eventAction.actionId
  local actionType
  if eventAction.oneShot then
    actionType = "One Shot"
  elseif eventAction.repeatSeconds then
    actionType = "Stateful · Repeat " .. tostring(eventAction.repeatSeconds) .. "s"
  else
    actionType = "Stateful"
  end
  if eventAction.enabled == false then actionType = "Disabled " .. actionType end
  if not action then actionType = actionType .. " · Unavailable" end
  return label .. " — " .. actionType
end

-- Return one display row per Event Action for Inspector ListBox viewers.
function FugSchedulerRuntime.formatEventActionLines(item)
  if not item or type(item.event.actions) ~= "table" or #item.event.actions == 0 then return {"None"} end
  local lines = {}
  for _, eventAction in ipairs(item.event.actions) do
    table.insert(lines, FugSchedulerRuntime.formatEventAction(eventAction))
  end
  return lines
end

-- Format ordered Event Actions as a concise comma-separated output-pin summary.
function FugSchedulerRuntime.formatEventActions(item)
  return table.concat(FugSchedulerRuntime.formatEventActionLines(item), ", ")
end

-- Populate a scrollable Inspector Action viewer with one Action per row.
function FugSchedulerRuntime.refreshEventActionViewer(viewerName, item)
  FugSchedulerRuntime.refreshLineViewer(viewerName, table.concat(FugSchedulerRuntime.formatEventActionLines(item), "\n"))
end

-- Format a non-negative countdown from the resolved timestamp to the next Event.
function FugSchedulerRuntime.formatCountdown(fromTimestamp, nextTimestamp)
  if not nextTimestamp then return "N/A" end
  local seconds = math.max(0, math.floor(nextTimestamp - fromTimestamp))
  local days = math.floor(seconds / 86400)
  local hours = math.floor((seconds % 86400) / 3600)
  local minutes = math.floor((seconds % 3600) / 60)
  local remainingSeconds = seconds % 60
  if days > 0 then return string.format("%d days %02d:%02d:%02d", days, hours, minutes, remainingSeconds) end
  return string.format("%02d:%02d:%02d", hours, minutes, remainingSeconds)
end

-- Refresh the selected Slot Inspector countdowns from its live cursor without rebuilding status.
function FugSchedulerRuntime.refreshInspectorLiveCountdowns(plan, timestamp)
  if not plan or tonumber(FugSchedulerRuntime.selectedSlotNumber) ~= plan.slotNumber then return end
  if Controls.TestDateTime and (Controls.TestDateTime.String or "") ~= "" then return end
  local now = tonumber(timestamp) or os.time()
  FugSchedulerRuntime.setText(
    "Countdown",
    FugSchedulerRuntime.formatCountdown(now, plan.nextOccurrence and plan.nextOccurrence.timestamp or nil)
  )
  local slot = plan.scheduler and plan.scheduler._pauseSlot or nil
  local intent = slot and slot.paused and slot.pauseIntent or nil
  local remainingTimestamp = intent and (intent.expiresAt or (intent.target and intent.target.timestamp)) or nil
  FugSchedulerRuntime.setText(
    "InspectorPauseRemaining",
    slot and slot.paused and FugSchedulerRuntime.formatCountdown(now, remainingTimestamp) or "N/A"
  )
end

-- Return the selected Scheduler Definition, falling back to the first library entry.
function FugSchedulerRuntime.selectedScheduler()
  if not FugSchedulerRuntime.activeSchedule then return nil end
  local selectedId = FugSchedulerRuntime.selectedSchedulerId
  if not selectedId and Controls.SchedulerDefinitionSelect then
    selectedId = FugSchedulerRuntime.choiceId(Controls.SchedulerDefinitionSelect.String)
  end
  return FugSchedulerRuntime.activeSchedule._schedulersById[selectedId] or
    FugSchedulerRuntime.activeSchedule.schedulers[1]
end

-- Return one configured slot and its assigned Scheduler Definition, when present.
function FugSchedulerRuntime.slotAssignment(slotNumber)
  local schedule = FugSchedulerRuntime.activeSchedule
  local slot = schedule and schedule._slotsByNumber[slotNumber] or nil
  local scheduler = slot and slot.schedulerId and schedule._schedulersById[slot.schedulerId] or nil
  return slot, scheduler
end

-- Populate the Scheduler Definition selector while preserving stable-ID selection.
function FugSchedulerRuntime.refreshSchedulerChoices()
  if not Controls.SchedulerDefinitionSelect or not FugSchedulerRuntime.activeSchedule then return end
  local choices = {}
  for _, scheduler in ipairs(FugSchedulerRuntime.activeSchedule.schedulers) do
    table.insert(choices, {Text = scheduler.label, Id = scheduler.id})
  end
  Controls.SchedulerDefinitionSelect.Choices = choices
  local selectedId = FugSchedulerRuntime.selectedSchedulerId
  if not FugSchedulerRuntime.activeSchedule._schedulersById[selectedId] then
    selectedId = FugSchedulerRuntime.activeSchedule.schedulers[1].id
  end
  FugSchedulerRuntime.selectedSchedulerId = selectedId
  local selected = FugSchedulerRuntime.activeSchedule._schedulersById[selectedId]
  Controls.SchedulerDefinitionSelect.String = FugSchedulerRuntime.encodeChoice(selected.label, selected.id)
end

-- Format one Event with preference-formatted occurrence date and time for slot displays.
function FugSchedulerRuntime.overviewEventText(event)
  if not event then return "—" end
  local label = tostring(event.label or event.id or "Unnamed Event")
  local dateText = FugSchedulerRuntime.formatDisplayDate(event.date or "", FugSchedulerRuntime.dateFormatPreference())
  if dateText == "" then return label end
  return string.format("%s (%s %s)", label, dateText, tostring(event.time or ""))
end

-- Format the active resolution source and Day Pattern as one compact path.
function FugSchedulerRuntime.overviewPatternText(status)
  if not status or not status.resolution then return "—" end
  local source = tostring(status.resolution.source or "Pattern")
  local separator = string.find(source, ": ", 1, true)
  if separator then source = string.sub(source, separator + 2) end
  return source .. " / " .. tostring(status.resolution.dayPatternLabel or "—")
end

-- Refresh every stable Scheduler Slot control and show only the active eight-row UI bank.
function FugSchedulerRuntime.refreshSlotControls()
  if not FugSchedulerRuntime.activeSchedule then return end
  local slotCount = FugSchedulerRuntime.slotCount()
  local bankCount = math.max(1, math.ceil(slotCount / FugSchedulerSlotRowsPerBank))
  FugSchedulerRuntime.slotBank = math.max(1, math.min(FugSchedulerRuntime.slotBank or 1, bankCount))
  if Controls.SchedulerSlotsBankStatus then
    Controls.SchedulerSlotsBankStatus.String = string.format("Page %d of %d (Slots %d-%d)",
      FugSchedulerRuntime.slotBank, bankCount,
      ((FugSchedulerRuntime.slotBank - 1) * FugSchedulerSlotRowsPerBank) + 1,
      math.min(slotCount, FugSchedulerRuntime.slotBank * FugSchedulerSlotRowsPerBank))
  end
  if Controls.SchedulerSlotsPreviousBank then Controls.SchedulerSlotsPreviousBank.IsDisabled = FugSchedulerRuntime.slotBank <= 1 end
  if Controls.SchedulerSlotsNextBank then Controls.SchedulerSlotsNextBank.IsDisabled = FugSchedulerRuntime.slotBank >= bankCount end

  local statuses = FugSchedulerRuntime.globalStatus and FugSchedulerRuntime.globalStatus.slots or {}
  local statusBySlot = {}
  for _, status in ipairs(statuses) do statusBySlot[status.slot] = status end
  FugSchedulerRuntime.updatingSlotControls = true
  for slotNumber = 1, slotCount do
    local slot, scheduler = FugSchedulerRuntime.slotAssignment(slotNumber)
    local status = statusBySlot[slotNumber]
    local visible = math.floor((slotNumber - 1) / FugSchedulerSlotRowsPerBank) + 1 == FugSchedulerRuntime.slotBank
    local assignedElsewhere = FugSchedulerRuntime.activeSchedule._assignedSlotBySchedulerId
    local choices = {{Text = "Unassigned", Id = ""}}
    for _, definition in ipairs(FugSchedulerRuntime.activeSchedule.schedulers) do
      local assignedSlot = assignedElsewhere[definition.id]
      if not assignedSlot or assignedSlot == slotNumber then
        table.insert(choices, {Text = definition.label, Id = definition.id})
      end
    end
    local numberControl = countedControl("SchedulerSlotNumber", slotNumber)
    local definitionControl = countedControl("SchedulerSlotDefinition", slotNumber)
    local idControl = countedControl("SchedulerSlotAssignedId", slotNumber)
    local enabledControl = countedControl("SchedulerSlotEnabled", slotNumber)
    local pausedControl = countedControl("SchedulerSlotPaused", slotNumber)
    local pauseModeControl = countedControl("SchedulerSlotPauseMode", slotNumber)
    local pauseDurationControl = countedControl("SchedulerSlotPauseDurationMinutes", slotNumber)
    local pauseUntilControl = countedControl("SchedulerSlotPauseUntilTime", slotNumber)
    local pauseStatusControl = countedControl("SchedulerSlotPauseStatus", slotNumber)
    local patternControl = countedControl("SchedulerSlotCurrentPattern", slotNumber)
    local currentControl = countedControl("SchedulerSlotCurrentEvent", slotNumber)
    local nextControl = countedControl("SchedulerSlotNextEvent", slotNumber)
    local nextTimeControl = countedControl("SchedulerSlotNextTime", slotNumber)
    local rowControls = {numberControl, definitionControl, enabledControl, pausedControl, patternControl, currentControl, nextControl}
    for _, control in ipairs(rowControls) do if control then control.IsInvisible = not visible end end
    if numberControl then numberControl.String = tostring(slotNumber) end
    if definitionControl then
      definitionControl.Choices = choices
      definitionControl.String = scheduler and FugSchedulerRuntime.encodeChoice(scheduler.label, scheduler.id) or
        FugSchedulerRuntime.encodeChoice("Unassigned", "")
    end
    if idControl then idControl.String = scheduler and scheduler.id or "" end
    if enabledControl then
      enabledControl.Boolean = slot and slot.enabled == true or false
      enabledControl.IsDisabled = scheduler == nil
      enabledControl.Legend = ""
    end
    if pausedControl then
      pausedControl.Boolean = slot and slot.paused == true or false
      pausedControl.IsDisabled = scheduler == nil
      pausedControl.Legend = FugSchedulerRuntime.pauseModeAbbreviation(slot and slot.pauseMode or "Manual")
    end
    if pauseModeControl then
      pauseModeControl.Choices = FugSchedulerRuntime.pauseModeChoices()
      pauseModeControl.String = FugSchedulerRuntime.encodeChoice(
        PauseModes[slot and slot.pauseMode or "Manual"].label,
        slot and slot.pauseMode or "Manual"
      )
      pauseModeControl.IsDisabled = scheduler == nil
    end
    if pauseDurationControl then
      pauseDurationControl.String = tostring(slot and slot.pauseDurationMinutes or 60)
      pauseDurationControl.IsDisabled = scheduler == nil or slot.pauseMode ~= "Duration"
    end
    if pauseUntilControl then
      pauseUntilControl.String = slot and slot.pauseUntilTime or ""
      pauseUntilControl.IsDisabled = scheduler == nil or slot.pauseMode ~= "UntilTime"
    end
    if pauseStatusControl then pauseStatusControl.String = FugSchedulerRuntime.pauseStatusText(slot) end
    if patternControl then patternControl.String = scheduler and FugSchedulerRuntime.overviewPatternText(status) or "—" end
    if currentControl then currentControl.String = scheduler and FugSchedulerRuntime.overviewEventText(status and status.currentEvent) or "—" end
    if nextControl then nextControl.String = scheduler and FugSchedulerRuntime.overviewEventText(status and status.nextEvent) or "—" end
    if nextTimeControl then nextTimeControl.String = status and status.nextEvent and os.date("%Y-%m-%d %H:%M", status.nextEvent.timestamp) or "" end
  end
  FugSchedulerRuntime.updatingSlotControls = false
end

-- Refresh the Inspector selector and detailed runtime controls for one slot.
function FugSchedulerRuntime.refreshInspector()
  if not FugSchedulerRuntime.activeSchedule or not Controls.InspectorSlotSelect then return end
  local choices = {}
  for slotNumber = 1, FugSchedulerRuntime.slotCount() do
    local _, scheduler = FugSchedulerRuntime.slotAssignment(slotNumber)
    local label = scheduler and ("Slot " .. slotNumber .. " — " .. scheduler.label) or ("Slot " .. slotNumber .. " — Unassigned")
    table.insert(choices, {Text = label, Id = slotNumber})
  end
  Controls.InspectorSlotSelect.Choices = choices
  local slotNumber = tonumber(FugSchedulerRuntime.selectedSlotNumber) or 1
  slotNumber = math.max(1, math.min(FugSchedulerRuntime.slotCount(), slotNumber))
  FugSchedulerRuntime.selectedSlotNumber = slotNumber
  local slot, scheduler = FugSchedulerRuntime.slotAssignment(slotNumber)
  Controls.InspectorSlotSelect.String = FugSchedulerRuntime.encodeChoice(choices[slotNumber].Text, slotNumber)
  FugSchedulerRuntime.updatingInspectorControls = true
  if Controls.InspectorSlotEnabled then
    Controls.InspectorSlotEnabled.Boolean = slot and slot.enabled == true or false
    Controls.InspectorSlotEnabled.IsDisabled = scheduler == nil
    Controls.InspectorSlotEnabled.Legend = "Enable"
  end
  if Controls.InspectorSlotPaused then
    Controls.InspectorSlotPaused.Boolean = slot and slot.paused == true or false
    Controls.InspectorSlotPaused.IsDisabled = scheduler == nil
    Controls.InspectorSlotPaused.Legend = "Pause"
  end
  if Controls.InspectorPauseMode then
    Controls.InspectorPauseMode.Choices = FugSchedulerRuntime.pauseModeChoices()
    local modeId = slot and slot.pauseMode or "Manual"
    Controls.InspectorPauseMode.String = FugSchedulerRuntime.encodeChoice(PauseModes[modeId].label, modeId)
    Controls.InspectorPauseMode.IsDisabled = scheduler == nil
  end
  if Controls.InspectorPauseDurationMinutes then
    Controls.InspectorPauseDurationMinutes.String = tostring(slot and slot.pauseDurationMinutes or 60)
    Controls.InspectorPauseDurationMinutes.IsDisabled = scheduler == nil or slot.pauseMode ~= "Duration"
  end
  if Controls.InspectorPauseUntilTime then
    Controls.InspectorPauseUntilTime.String = slot and slot.pauseUntilTime or ""
    Controls.InspectorPauseUntilTime.IsDisabled = scheduler == nil or slot.pauseMode ~= "UntilTime"
  end
  FugSchedulerRuntime.updatingInspectorControls = false
  local intent = slot and slot.pauseIntent or nil
  FugSchedulerRuntime.setText("InspectorSchedulerName", scheduler and scheduler.label or "Unassigned")
  FugSchedulerRuntime.setText("InspectorEnableStatus", FugSchedulerRuntime.inspectorEnableStatus(slot, scheduler))
  FugSchedulerRuntime.setText("InspectorPauseStatus", FugSchedulerRuntime.pauseStatusText(slot))
  FugSchedulerRuntime.setText("InspectorPauseRequested",
    intent and FugSchedulerRuntime.formatPauseTimestamp(intent.requestedAt) or "None")
  FugSchedulerRuntime.setText("InspectorPauseTarget", FugSchedulerRuntime.pauseTargetText(slot))
  local remainingTimestamp = intent and (intent.expiresAt or (intent.target and intent.target.timestamp)) or nil
  FugSchedulerRuntime.setText("InspectorPauseRemaining",
    slot and slot.paused and FugSchedulerRuntime.formatCountdown(os.time(), remainingTimestamp) or "N/A")
  local plan = scheduler and FugSchedulerRuntime.runtimePlans[scheduler.id] or nil
  local canAdvance = scheduler ~= nil and slot.enabled == true and FugSchedulerRuntime.automaticExecutionEnabled() and
    plan ~= nil and plan.nextOccurrence ~= nil
  local canRestore = scheduler ~= nil and plan ~= nil and slot.advancedOccurrence ~= nil
  if Controls.InspectorAdvanceNextEvent then Controls.InspectorAdvanceNextEvent.IsDisabled = not canAdvance end
  if Controls.InspectorRestoreSchedule then Controls.InspectorRestoreSchedule.IsDisabled = not canRestore end
  if slot and slot.advancedOccurrence then
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "Advanced early; scheduled edge will be suppressed until " ..
      FugSchedulerRuntime.formatPauseTimestamp(slot.advancedOccurrence.timestamp))
  elseif not scheduler then
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "Assign a Scheduler Definition to use transport controls")
  elseif not FugSchedulerRuntime.automaticExecutionEnabled() then
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "Master Enable must be on to advance")
  elseif not slot.enabled then
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "Enable this Scheduler Slot to advance")
  elseif not plan or not plan.nextOccurrence then
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "No next Event is available")
  else
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "No manual advance is active. Ready to advance to " ..
      FugSchedulerRuntime.formatEvent(plan.nextOccurrence))
  end
  local result = scheduler and FugSchedulerRuntime.resolutionResultsById[scheduler.id] or nil
  if scheduler and result then
    FugSchedulerRuntime.publishResolution(scheduler, result)
  else
    for _, name in ipairs({"ResolutionSource", "ResolvedDayPattern", "PreviousEvent", "CurrentEvent",
      "CurrentEventActions", "NextEvent", "NextEventActions", "NextEventTime", "Countdown"}) do
      FugSchedulerRuntime.setText(name, "Unassigned")
    end
    FugSchedulerRuntime.refreshLineViewer("CurrentEventActionsViewer", "Unassigned")
    FugSchedulerRuntime.refreshLineViewer("NextEventActionsViewer", "Unassigned")
  end
end

-- Refresh every selected-definition editor after a library selector change.
function FugSchedulerRuntime.refreshSelectedSchedulerViews(message)
  local scheduler = FugSchedulerRuntime.selectedScheduler()
  if Controls.SchedulerDefinitionSelect and scheduler then
    Controls.SchedulerDefinitionSelect.String = FugSchedulerRuntime.encodeChoice(scheduler.label, scheduler.id)
  end
  FugSchedulerRuntime.overrideDateBuffer = nil
  local selectionMessage = message or ("Selected Scheduler Definition " .. tostring(scheduler and scheduler.label or ""))
  FugSchedulerRuntime.refreshSchedulerEditor(selectionMessage)
  FugSchedulerRuntime.refreshDayPatternEditor(selectionMessage)
  FugSchedulerRuntime.refreshWeekPatternEditor(selectionMessage)
  FugSchedulerRuntime.refreshOverrideEditor(selectionMessage)
  FugSchedulerRuntime.refreshSlotControls()
end

-- Refresh the Scheduler Definition editor and its slot-assignment helper.
function FugSchedulerRuntime.refreshSchedulerEditor(message)
  if not FugSchedulerRuntime.activeSchedule then return end
  local scheduler = FugSchedulerRuntime.selectedScheduler()
  if not scheduler then return end
  FugSchedulerRuntime.updatingSchedulerEditor = true
  if Controls.SchedulerDefinitionLabel then Controls.SchedulerDefinitionLabel.String = scheduler.label end
  if Controls.SchedulerDefinitionDefaultWeekPattern then
    local choices = {}
    for _, weekPattern in ipairs(scheduler.weekPatterns) do table.insert(choices, {Text = weekPattern.label, Id = weekPattern.id}) end
    Controls.SchedulerDefinitionDefaultWeekPattern.Choices = choices
    local selected = scheduler._weekPatternsById[scheduler.defaultWeekPatternId]
    Controls.SchedulerDefinitionDefaultWeekPattern.String = FugSchedulerRuntime.encodeChoice(selected.label, selected.id)
  end
  local assignedSlot = FugSchedulerRuntime.activeSchedule._assignedSlotBySchedulerId[scheduler.id]
  if Controls.SchedulerDefinitionAssignedSlot then
    Controls.SchedulerDefinitionAssignedSlot.String = assignedSlot and ("Scheduler Slot " .. assignedSlot) or "Unassigned"
  end
  if Controls.UnassignSchedulerDefinition then Controls.UnassignSchedulerDefinition.IsDisabled = assignedSlot == nil end
  if Controls.DeleteSchedulerDefinition then
    Controls.DeleteSchedulerDefinition.IsDisabled = #FugSchedulerRuntime.activeSchedule.schedulers <= 1 or assignedSlot ~= nil
  end
  FugSchedulerRuntime.updatingSchedulerEditor = false
  if message then FugSchedulerRuntime.setText("SchedulerDefinitionEditorStatus", message) end
end

-- Return aggregate counts used by load and commit status messages.
function FugSchedulerRuntime.scheduleSummary(schedule, warningCount)
  local dayPatternCount, weekPatternCount, overrideCount = 0, 0, 0
  for _, scheduler in ipairs(schedule.schedulers) do
    dayPatternCount = dayPatternCount + #scheduler.dayPatterns
    weekPatternCount = weekPatternCount + #scheduler.weekPatterns
    overrideCount = overrideCount + #scheduler.overrides
  end
  return string.format(
    "%d Scheduler Definitions, %d Day Patterns, %d Week Patterns, %d Overrides; %d warnings",
    #schedule.schedulers,
    dayPatternCount,
    weekPatternCount,
    overrideCount,
    warningCount
  )
end

-- Return Event and Event Action counts used to decide whether UI/status refresh should be deferred.
function FugSchedulerRuntime.scheduleWorkload(schedule)
  local eventCount, actionCount = 0, 0
  for _, scheduler in ipairs(schedule.schedulers or {}) do
    for _, dayPattern in ipairs(scheduler.dayPatterns or {}) do
      eventCount = eventCount + #(dayPattern.events or {})
      for _, event in ipairs(dayPattern.events or {}) do actionCount = actionCount + #(event.actions or {}) end
    end
  end
  return eventCount, actionCount
end

-- Refresh a large installed model in bounded Scheduler chunks and discard obsolete deferred work.
function FugSchedulerRuntime.deferInstalledScheduleRefresh(summary)
  FugSchedulerRuntime.deferredRefreshGeneration = FugSchedulerRuntime.deferredRefreshGeneration + 1
  local generation = FugSchedulerRuntime.deferredRefreshGeneration
  local schedule = FugSchedulerRuntime.activeSchedule
  Timer.CallAfter(function()
    if generation ~= FugSchedulerRuntime.deferredRefreshGeneration or schedule ~= FugSchedulerRuntime.activeSchedule then return end
    local requested = Controls.TestDateTime and Controls.TestDateTime.String or ""
    local timestamp, parseError = FugSchedulerRuntime.parseDateTime(requested)
    if not timestamp then
      FugSchedulerRuntime.setText("ScheduleStatus", "Test date/time error: " .. tostring(parseError))
      return
    end
    local assigned = {}
    for _, slot in ipairs(schedule.schedulerSlots) do
      if slot.schedulerId then table.insert(assigned, schedule._schedulersById[slot.schedulerId]) end
    end
    local state = {index = 1, statuses = {}, resultsById = {}, hasResolutionError = false}
    local function step()
      if generation ~= FugSchedulerRuntime.deferredRefreshGeneration or schedule ~= FugSchedulerRuntime.activeSchedule then return end
      local lastIndex = math.min(#assigned, state.index + 1)
      for index = state.index, lastIndex do
        local scheduler = assigned[index]
        local resolveOk, result = pcall(function()
          local plan = FugSchedulerRuntime.runtimePlans[scheduler.id]
          if requested == "" and plan and plan.currentOccurrence then
            return FugSchedulerRuntime.planResolutionResult(plan, timestamp)
          end
          return FugSchedulerRuntime.resolveAt(scheduler, timestamp)
        end)
        if resolveOk then
          state.resultsById[scheduler.id] = result
          table.insert(state.statuses, FugSchedulerRuntime.buildSchedulerStatus(scheduler, result, nil))
        else
          state.hasResolutionError = true
          table.insert(state.statuses, FugSchedulerRuntime.buildSchedulerStatus(scheduler, nil, result))
        end
      end
      state.index = lastIndex + 1
      if state.index <= #assigned then
        Timer.CallAfter(step, 0.02)
        return
      end
      FugSchedulerRuntime.resolutionResultsById = state.resultsById
      FugSchedulerRuntime.publishGlobalStatus(timestamp, state.statuses, state.hasResolutionError)
      local _, selected = FugSchedulerRuntime.slotAssignment(FugSchedulerRuntime.selectedSlotNumber or 1)
      local selectedResult = selected and state.resultsById[selected.id] or nil
      if selected and selectedResult then FugSchedulerRuntime.publishResolution(selected, selectedResult) end
      Timer.CallAfter(function()
        if generation ~= FugSchedulerRuntime.deferredRefreshGeneration or schedule ~= FugSchedulerRuntime.activeSchedule then return end
        FugSchedulerRuntime.refreshSchedulerEditor(summary)
        FugSchedulerRuntime.refreshDayPatternEditor(summary)
        FugSchedulerRuntime.refreshWeekPatternEditor(summary)
        FugSchedulerRuntime.refreshOverrideEditor(summary)
        FugSchedulerRuntime.refreshSlotControls()
        FugSchedulerRuntime.refreshInspector()
        FugSchedulerRuntime.refreshStatus()
      end, 0.02)
    end
    step()
  end, 2.1)
end

-- Atomically install a completely validated model and rebuild every derived view.
function FugSchedulerRuntime.installValidatedSchedule(validated, warnings, selectedId, statusPrefix)
  FugSchedulerRuntime.activeSchedule = validated
  FugSchedulerRuntime.scheduleWarnings = warnings or {}
  FugSchedulerRuntime.synchronizeRuntimePlans(validated)
  FugSchedulerRuntime.selectedSchedulerId = selectedId
  FugSchedulerRuntime.refreshSchedulerChoices()

  local summary = (statusPrefix or "Loaded") .. " " .. FugSchedulerRuntime.scheduleSummary(validated, #FugSchedulerRuntime.scheduleWarnings)
  FugSchedulerRuntime.setText("ScheduleStatus", summary)
  FugSchedulerRuntime.logLine(summary)
  for _, warning in ipairs(FugSchedulerRuntime.scheduleWarnings) do
    FugSchedulerRuntime.logLine("Schedule warning: " .. warning)
  end

  local eventCount, actionCount = FugSchedulerRuntime.scheduleWorkload(validated)
  -- Physical Cores have a tighter per-callback execution budget than Designer. Defer broad
  -- status/UI publication before medium-large schedules reach that budget during an edit.
  if #validated.schedulers >= 8 or
      eventCount >= FugSchedulerRuntime.deferredRefreshEventThreshold or
      actionCount >= FugSchedulerRuntime.deferredRefreshActionThreshold then
    FugSchedulerRuntime.setText("ScheduleStatus", summary .. "; refreshing status asynchronously")
    FugSchedulerRuntime.deferInstalledScheduleRefresh(summary)
    FugSchedulerRuntime.refreshStatus()
  else
    FugSchedulerRuntime.deferredRefreshGeneration = FugSchedulerRuntime.deferredRefreshGeneration + 1
    FugSchedulerRuntime.resolveSelectedTime()
    FugSchedulerRuntime.refreshSchedulerEditor(summary)
    FugSchedulerRuntime.refreshDayPatternEditor(summary)
    FugSchedulerRuntime.refreshWeekPatternEditor(summary)
    FugSchedulerRuntime.refreshOverrideEditor(summary)
    FugSchedulerRuntime.refreshSlotControls()
    FugSchedulerRuntime.refreshInspector()
    FugSchedulerRuntime.refreshStatus()
  end
end

-- Apply one editor mutation atomically, slicing large full-model transactions across callbacks.
function FugSchedulerRuntime.commitScheduleEdit(description, editFunction, selectedId, feedbackControl)
  feedbackControl = feedbackControl or "SchedulerDefinitionEditorStatus"
  local activeSchedule = FugSchedulerRuntime.activeSchedule
  if not activeSchedule then
    FugSchedulerRuntime.setText(feedbackControl, "Edit rejected: no valid Schedule is loaded")
    return false
  end
  if FugSchedulerRuntime.editTransactionPending then
    FugSchedulerRuntime.setText(feedbackControl, "Edit rejected: another configuration edit is still being applied")
    return false
  end

  -- Restore every editor before publishing a transaction failure message.
  local function reject(message)
    FugSchedulerRuntime.editTransactionPending = false
    FugSchedulerRuntime.logLine(message, LogLevel.ERROR)
    FugSchedulerRuntime.refreshSchedulerEditor()
    FugSchedulerRuntime.refreshDayPatternEditor()
    FugSchedulerRuntime.refreshWeekPatternEditor()
    FugSchedulerRuntime.refreshOverrideEditor()
    FugSchedulerRuntime.setText(feedbackControl, message)
    return false
  end

  -- Publish a completely prepared transaction only if no intervening operational edit occurred.
  local startingRevision = tonumber(activeSchedule.revision) or 0
  local targetId = selectedId or FugSchedulerRuntime.selectedSchedulerId
  local function persistAndInstall(validated, warnings, serialized)
    if FugSchedulerRuntime.activeSchedule ~= activeSchedule or
        (tonumber(activeSchedule.revision) or 0) ~= startingRevision then
      return reject("Edit rejected: configuration changed while the edit was being applied; retry the edit")
    end
    FugSchedulerRuntime.writingScheduleData = true
    local writeOk, writeError = pcall(function() Controls.ScheduleData.String = serialized end)
    FugSchedulerRuntime.writingScheduleData = false
    if not writeOk then return reject("Edit rejected: ScheduleData write failed: " .. tostring(writeError)) end

    FugSchedulerRuntime.editTransactionPending = false
    FugSchedulerRuntime.installValidatedSchedule(validated, warnings, targetId, "Committed")
    local commitMessage = description .. " committed at revision " .. validated.revision
    if feedbackControl == "DayPatternEditorStatus" then
      FugSchedulerRuntime.refreshDayPatternEditor(commitMessage)
    elseif feedbackControl == "WeekPatternEditorStatus" then
      FugSchedulerRuntime.refreshWeekPatternEditor(commitMessage)
    elseif feedbackControl == "OverrideEditorStatus" then
      FugSchedulerRuntime.refreshOverrideEditor(commitMessage)
    else
      FugSchedulerRuntime.setText(feedbackControl, commitMessage)
    end
    return true
  end

  local candidate = FugSchedulerRuntime.copyPersisted(activeSchedule)
  local editOk, editResult, editError = pcall(editFunction, candidate)
  if not editOk then return reject("Edit rejected: " .. tostring(editResult)) end
  if editResult == false then return reject("Edit rejected: " .. tostring(editError or description)) end
  candidate.schemaVersion = 2
  candidate.revision = startingRevision + 1

  local eventCount, actionCount = FugSchedulerRuntime.scheduleWorkload(activeSchedule)
  local requiresSlicedTransaction = #activeSchedule.schedulers >= 8 or
    eventCount >= FugSchedulerRuntime.deferredRefreshEventThreshold or
    actionCount >= FugSchedulerRuntime.deferredRefreshActionThreshold

  if not requiresSlicedTransaction then
    local validated, warnings, validationError = FugSchedulerRuntime.validateSchedule(candidate)
    if not validated then return reject("Edit rejected: " .. tostring(validationError)) end
    local persisted = FugSchedulerRuntime.copyPersisted(validated)
    FugSchedulerRuntime.normalizeScheduleArrays(persisted)
    local serialized = FugSchedulerRuntime.encodeCompactJson(persisted)
    if serialized == "" then return reject("Edit rejected: ScheduleData JSON serialization failed") end
    return persistAndInstall(validated, warnings, serialized)
  end

  FugSchedulerRuntime.editTransactionPending = true
  FugSchedulerRuntime.setText(feedbackControl, description .. " is being applied")
  Timer.CallAfter(function()
    if FugSchedulerRuntime.activeSchedule ~= activeSchedule or
        (tonumber(activeSchedule.revision) or 0) ~= startingRevision then
      reject("Edit rejected: configuration changed while the edit was being applied; retry the edit")
      return
    end
    local validateOk, validated, warnings, validationError = pcall(FugSchedulerRuntime.validateSchedule, candidate)
    if not validateOk then
      reject("Edit rejected: " .. tostring(validated))
      return
    end
    if not validated then
      reject("Edit rejected: " .. tostring(validationError))
      return
    end

    Timer.CallAfter(function()
      local copyOk, persisted = pcall(FugSchedulerRuntime.copyPersisted, validated)
      if not copyOk then
        reject("Edit rejected: persisted configuration copy failed: " .. tostring(persisted))
        return
      end
      Timer.CallAfter(function()
        FugSchedulerRuntime.normalizeScheduleArrays(persisted)
        local serialized = FugSchedulerRuntime.encodeCompactJson(persisted)
        if serialized == "" then
          reject("Edit rejected: ScheduleData JSON serialization failed")
          return
        end
        Timer.CallAfter(function()
          persistAndInstall(validated, warnings, serialized)
        end, 0.02)
      end, 0.02)
    end, 0.02)
  end, 0.02)
  return true
end

-- Return the selected Scheduler's array index in a persisted candidate model.
function FugSchedulerRuntime.selectedSchedulerIndex(candidate)
  local selectedId = FugSchedulerRuntime.selectedSchedulerId
  for index, scheduler in ipairs(candidate.schedulers) do
    if scheduler.id == selectedId then return index end
  end
  return nil
end

-- Return the item with a stable ID from an ordered schema collection.
function FugSchedulerRuntime.itemById(items, id)
  for _, item in ipairs(items or {}) do
    if item.id == id then return item end
  end
  return nil
end

-- Return a unique operator-facing label by adding a numeric suffix when needed.
function FugSchedulerRuntime.uniqueLabel(items, baseLabel)
  local used = {}
  for _, item in ipairs(items or {}) do used[item.label] = true end
  if not used[baseLabel] then return baseLabel end

  local suffix = 2
  while used[baseLabel .. " " .. suffix] do suffix = suffix + 1 end
  return baseLabel .. " " .. suffix
end

-- Return the selected Day Pattern in the current Scheduler, falling back to its first pattern.
function FugSchedulerRuntime.selectedDayPattern()
  local scheduler = FugSchedulerRuntime.selectedScheduler()
  if not scheduler then return nil, nil end

  local selectedId = FugSchedulerRuntime.selectedDayPatternIds[scheduler.id]
  if not selectedId and Controls.DayPatternSelect then
    selectedId = FugSchedulerRuntime.choiceId(Controls.DayPatternSelect.String)
  end
  local dayPattern = scheduler._dayPatternsById[selectedId]
  if not dayPattern then dayPattern = scheduler.dayPatterns[1] end
  if dayPattern then FugSchedulerRuntime.selectedDayPatternIds[scheduler.id] = dayPattern.id end
  return scheduler, dayPattern
end

-- Return the selected Event in the current Day Pattern, falling back to its first Event.
function FugSchedulerRuntime.selectedEvent()
  local scheduler, dayPattern = FugSchedulerRuntime.selectedDayPattern()
  if not dayPattern then return scheduler, nil, nil end

  local selectedId = FugSchedulerRuntime.selectedEventIds[scheduler.id]
  if not selectedId and Controls.EventSelect then
    selectedId = FugSchedulerRuntime.choiceId(Controls.EventSelect.String)
  end
  local event = dayPattern._eventsById[selectedId]
  if not event then event = dayPattern.events[1] end
  if event then FugSchedulerRuntime.selectedEventIds[scheduler.id] = event.id end
  return scheduler, dayPattern, event
end

-- Build a runtime-only key for the selected Event Action row.
function FugSchedulerRuntime.eventActionSelectionKey(scheduler, event)
  if not scheduler or not event then return nil end
  return scheduler.id .. "\31" .. event.id
end

-- Return the currently selected Event Action row index when it still exists.
function FugSchedulerRuntime.selectedEventActionIndex()
  local scheduler, _, event = FugSchedulerRuntime.selectedEvent()
  if not event then return scheduler, event, nil end

  local key = FugSchedulerRuntime.eventActionSelectionKey(scheduler, event)
  local index = FugSchedulerRuntime.selectedEventActionIndexes[key]
  if #event.actions == 0 then index = nil end
  if index and (index < 1 or index > #event.actions) then index = nil end
  FugSchedulerRuntime.selectedEventActionIndexes[key] = index
  return scheduler, event, index
end

-- Return the selected Event Action assignment and its owning Event.
function FugSchedulerRuntime.selectedEventAction()
  local scheduler, event, index = FugSchedulerRuntime.selectedEventActionIndex()
  return scheduler, event, index and event.actions[index] or nil, index
end

-- Count every Week Pattern weekday and Override reference to one Day Pattern.
function FugSchedulerRuntime.dayPatternReferences(scheduler, dayPatternId)
  local weekdayCount = 0
  local weekPatternIds = {}
  local overrideCount = 0

  for _, weekPattern in ipairs(scheduler.weekPatterns or {}) do
    for _, weekday in ipairs({"Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"}) do
      if weekPattern.days[weekday] == dayPatternId then
        weekdayCount = weekdayCount + 1
        weekPatternIds[weekPattern.id] = true
      end
    end
  end
  for _, override in ipairs(scheduler.overrides or {}) do
    if override.type == "DayPattern" and override.patternId == dayPatternId then
      overrideCount = overrideCount + 1
    end
  end

  local weekPatternCount = 0
  for _ in pairs(weekPatternIds) do weekPatternCount = weekPatternCount + 1 end
  return {
    weekdayCount = weekdayCount,
    weekPatternCount = weekPatternCount,
    overrideCount = overrideCount,
    total = weekdayCount + overrideCount
  }
end

-- Return Events in chronological display order while preserving persisted row order for ties.
function FugSchedulerRuntime.sortedEventRows(dayPattern)
  local rows = {}
  for index, event in ipairs(dayPattern.events or {}) do
    table.insert(rows, {event = event, persistedIndex = index})
  end
  table.sort(rows, function(first, second)
    if first.event._minutes == second.event._minutes then
      return first.persistedIndex < second.persistedIndex
    end
    return first.event._minutes < second.event._minutes
  end)
  return rows
end

-- Enable or disable a declared control when it exists.
function FugSchedulerRuntime.setDisabled(name, disabled)
  if Controls[name] then Controls[name].IsDisabled = disabled == true end
end

-- Return warnings specific to the selected Day Pattern and Event editor context.
function FugSchedulerRuntime.dayPatternContextWarning(scheduler, dayPattern, event)
  local warnings = {}
  local labelMatches = 0
  for _, candidate in ipairs(scheduler.dayPatterns or {}) do
    if candidate.label == dayPattern.label then labelMatches = labelMatches + 1 end
  end
  if labelMatches > 1 then table.insert(warnings, "Duplicate Day Pattern label") end

  if event then
    local timeMatches = 0
    for _, candidate in ipairs(dayPattern.events or {}) do
      if candidate.time == event.time then timeMatches = timeMatches + 1 end
    end
    if timeMatches > 1 then
      table.insert(warnings, timeMatches .. " Events occur at " .. event.time .. "; persisted row order breaks ties")
    end
    if #event.actions == 0 then table.insert(warnings, "Selected Event has no Event Actions") end
  end
  return table.concat(warnings, " | ")
end

-- Refresh the three-column Day Pattern, Event, and Event Action editor.
function FugSchedulerRuntime.refreshDayPatternEditor(message)
  if not FugSchedulerRuntime.activeSchedule then return end
  local scheduler = FugSchedulerRuntime.selectedScheduler()
  if not scheduler then return end

  FugSchedulerRuntime.updatingDayPatternEditor = true

  local dayPatternChoices = {}
  local labelCounts = {}
  local labelSeen = {}
  for _, dayPattern in ipairs(scheduler.dayPatterns) do
    labelCounts[dayPattern.label] = (labelCounts[dayPattern.label] or 0) + 1
  end
  for _, dayPattern in ipairs(scheduler.dayPatterns) do
    labelSeen[dayPattern.label] = (labelSeen[dayPattern.label] or 0) + 1
    local text = dayPattern.label
    if labelCounts[dayPattern.label] > 1 then text = text .. " (" .. labelSeen[dayPattern.label] .. ")" end
    table.insert(dayPatternChoices, {Text = text, Id = dayPattern.id})
  end
  if Controls.DayPatternSelect then Controls.DayPatternSelect.Choices = dayPatternChoices end

  local _, dayPattern = FugSchedulerRuntime.selectedDayPattern()
  if dayPattern and Controls.DayPatternSelect then
    local selectedText = dayPattern.label
    if labelCounts[dayPattern.label] > 1 then
      local ordinal = 0
      for _, candidate in ipairs(scheduler.dayPatterns) do
        if candidate.label == dayPattern.label then ordinal = ordinal + 1 end
        if candidate.id == dayPattern.id then break end
      end
      selectedText = selectedText .. " (" .. ordinal .. ")"
    end
    Controls.DayPatternSelect.String = FugSchedulerRuntime.encodeChoice(selectedText, dayPattern.id)
  end

  if Controls.DayPatternLabel then Controls.DayPatternLabel.String = dayPattern and dayPattern.label or "" end
  local eventActionCount = 0
  for _, event in ipairs(dayPattern and dayPattern.events or {}) do eventActionCount = eventActionCount + #event.actions end
  FugSchedulerRuntime.setText("DayPatternSummary", dayPattern and string.format("%d Events, %d Event Actions", #dayPattern.events, eventActionCount) or "No Day Pattern")

  local references = dayPattern and FugSchedulerRuntime.dayPatternReferences(scheduler, dayPattern.id) or {total = 0}
  if dayPattern then
    FugSchedulerRuntime.setText("DayPatternReferences", string.format(
      "Used by %d weekdays in %d Week Patterns; %d Overrides",
      references.weekdayCount,
      references.weekPatternCount,
      references.overrideCount
    ))
  else
    FugSchedulerRuntime.setText("DayPatternReferences", "")
  end

  local eventChoices = {}
  local eventTextCounts = {}
  local eventTextSeen = {}
  for _, row in ipairs(dayPattern and FugSchedulerRuntime.sortedEventRows(dayPattern) or {}) do
    local text = row.event.time .. "  " .. row.event.label
    eventTextCounts[text] = (eventTextCounts[text] or 0) + 1
  end
  for _, row in ipairs(dayPattern and FugSchedulerRuntime.sortedEventRows(dayPattern) or {}) do
    local text = row.event.time .. "  " .. row.event.label
    eventTextSeen[text] = (eventTextSeen[text] or 0) + 1
    if eventTextCounts[text] > 1 then text = text .. " (" .. eventTextSeen[text] .. ")" end
    table.insert(eventChoices, {Text = text, Id = row.event.id})
  end
  if Controls.EventSelect then Controls.EventSelect.Choices = eventChoices end

  local _, _, event = FugSchedulerRuntime.selectedEvent()
  if event and Controls.EventSelect then
    local selectedText = event.time .. "  " .. event.label
    if eventTextCounts[selectedText] and eventTextCounts[selectedText] > 1 then
      local ordinal = 0
      for _, row in ipairs(FugSchedulerRuntime.sortedEventRows(dayPattern)) do
        local text = row.event.time .. "  " .. row.event.label
        if text == selectedText then ordinal = ordinal + 1 end
        if row.event.id == event.id then break end
      end
      selectedText = selectedText .. " (" .. ordinal .. ")"
    end
    Controls.EventSelect.String = FugSchedulerRuntime.encodeChoice(selectedText, event.id)
  elseif Controls.EventSelect then
    Controls.EventSelect.String = ""
  end

  if Controls.EventLabel then Controls.EventLabel.String = event and event.label or "" end
  if Controls.EventTime then Controls.EventTime.String = event and event.time or "" end
  FugSchedulerRuntime.setText("EventSummary", event and (#event.actions .. " Actions") or "No Event")

  local actionChoices = {}
  if event then
    for index, eventAction in ipairs(event.actions) do
      local action = FugSchedulerRuntime.actionsById[eventAction.actionId]
      local label = action and action.label or (eventAction.actionId .. " (unavailable)")
      local mode = eventAction.oneShot and "1x" or "state"
      local disabled = eventAction.enabled == false and " off" or ""
      table.insert(actionChoices, {Text = index .. "  " .. label .. " [" .. mode .. disabled .. "]", Id = tostring(index)})
    end
  end
  if Controls.EventActionSelect then Controls.EventActionSelect.Choices = actionChoices end

  local _, _, actionIndex = FugSchedulerRuntime.selectedEventActionIndex()
  if event and actionIndex and Controls.EventActionSelect then
    local eventAction = event.actions[actionIndex]
    local action = FugSchedulerRuntime.actionsById[eventAction.actionId]
    local label = action and action.label or (eventAction.actionId .. " (unavailable)")
    local mode = eventAction.oneShot and "1x" or "state"
    local disabled = eventAction.enabled == false and " off" or ""
    Controls.EventActionSelect.String = FugSchedulerRuntime.encodeChoice(
      actionIndex .. "  " .. label .. " [" .. mode .. disabled .. "]",
      tostring(actionIndex)
    )
  elseif Controls.EventActionSelect then
    Controls.EventActionSelect.String = ""
  end

  local selectedEventAction = actionIndex and event.actions[actionIndex] or nil
  if Controls.EventActionPicker then
    local attachedAction = selectedEventAction and FugSchedulerRuntime.actionsById[selectedEventAction.actionId] or nil
    Controls.EventActionPicker.String = attachedAction and
      FugSchedulerRuntime.encodeChoice(attachedAction.label, attachedAction.id) or ""
  end
  if Controls.EventActionMode then
    Controls.EventActionMode.Choices = {
      {Text = "Stateful", Id = "Stateful"},
      {Text = "One Shot", Id = "OneShot"}
    }
    if selectedEventAction then
      local modeId = selectedEventAction.oneShot and "OneShot" or "Stateful"
      Controls.EventActionMode.String = FugSchedulerRuntime.encodeChoice(
        selectedEventAction.oneShot and "One Shot" or "Stateful",
        modeId
      )
    else
      Controls.EventActionMode.String = ""
    end
  end
  if Controls.EventActionEnabled then Controls.EventActionEnabled.Boolean = selectedEventAction and selectedEventAction.enabled ~= false or false end
  if Controls.EventActionFireOnStartup then Controls.EventActionFireOnStartup.Boolean = selectedEventAction and selectedEventAction.fireOnStartup == true or false end
  if Controls.EventActionFireOnResume then Controls.EventActionFireOnResume.Boolean = selectedEventAction and selectedEventAction.fireOnResume == true or false end
  if Controls.EventActionRepeatSeconds then
    Controls.EventActionRepeatSeconds.String = selectedEventAction and selectedEventAction.repeatSeconds and tostring(selectedEventAction.repeatSeconds) or ""
  end

  FugSchedulerRuntime.setDisabled("DayPatternLabel", not dayPattern)
  FugSchedulerRuntime.setDisabled("DuplicateDayPattern", not dayPattern)
  FugSchedulerRuntime.setDisabled("DeleteDayPattern", not dayPattern or references.total > 0 or #scheduler.dayPatterns <= 1)
  FugSchedulerRuntime.setDisabled("EventSelect", not dayPattern or #dayPattern.events == 0)
  FugSchedulerRuntime.setDisabled("EventLabel", not event)
  FugSchedulerRuntime.setDisabled("EventTime", not event)
  FugSchedulerRuntime.setDisabled("AddEvent", not dayPattern)
  FugSchedulerRuntime.setDisabled("DuplicateEvent", not event)
  FugSchedulerRuntime.setDisabled("DeleteEvent", not event)
  FugSchedulerRuntime.setDisabled("EventActionSelect", not event or #event.actions == 0)
  FugSchedulerRuntime.setDisabled("EventActionPicker", not selectedEventAction or #FugSchedulerRuntime.orderedActions == 0)
  FugSchedulerRuntime.setDisabled("AddEventAction", not event or #FugSchedulerRuntime.orderedActions == 0)
  FugSchedulerRuntime.setDisabled("EventActionEnabled", not selectedEventAction)
  FugSchedulerRuntime.setDisabled("EventActionMode", not selectedEventAction)
  FugSchedulerRuntime.setDisabled("EventActionFireOnStartup", not selectedEventAction or selectedEventAction.oneShot)
  FugSchedulerRuntime.setDisabled("EventActionFireOnResume", not selectedEventAction or selectedEventAction.oneShot)
  FugSchedulerRuntime.setDisabled("EventActionRepeatSeconds", not selectedEventAction or selectedEventAction.oneShot)
  FugSchedulerRuntime.setDisabled("DeleteEventAction", not actionIndex)
  FugSchedulerRuntime.setDisabled("MoveEventActionUp", not actionIndex or actionIndex <= 1)
  FugSchedulerRuntime.setDisabled("MoveEventActionDown", not actionIndex or actionIndex >= #(event and event.actions or {}))

  FugSchedulerRuntime.updatingDayPatternEditor = false

  local contextWarning = dayPattern and FugSchedulerRuntime.dayPatternContextWarning(scheduler, dayPattern, event) or ""
  if message and contextWarning ~= "" then
    FugSchedulerRuntime.setText("DayPatternEditorStatus", message .. " | " .. contextWarning)
  elseif message then
    FugSchedulerRuntime.setText("DayPatternEditorStatus", message)
  elseif contextWarning ~= "" then
    FugSchedulerRuntime.setText("DayPatternEditorStatus", contextWarning)
  end
end

-- Return the selected Week Pattern in the current Scheduler, falling back to its first pattern.
function FugSchedulerRuntime.selectedWeekPattern()
  local scheduler = FugSchedulerRuntime.selectedScheduler()
  if not scheduler then return nil, nil end

  local selectedId = FugSchedulerRuntime.selectedWeekPatternIds[scheduler.id]
  if not selectedId and Controls.WeekPatternSelect then
    selectedId = FugSchedulerRuntime.choiceId(Controls.WeekPatternSelect.String)
  end
  local weekPattern = scheduler._weekPatternsById[selectedId]
  if not weekPattern then weekPattern = scheduler.weekPatterns[1] end
  if weekPattern then FugSchedulerRuntime.selectedWeekPatternIds[scheduler.id] = weekPattern.id end
  return scheduler, weekPattern
end

-- Count Scheduler-default and Override references to one Week Pattern, including disabled Overrides.
function FugSchedulerRuntime.weekPatternReferences(scheduler, weekPatternId)
  local overrideCount = 0
  for _, override in ipairs(scheduler.overrides or {}) do
    if override.type == "WeekPattern" and override.patternId == weekPatternId then
      overrideCount = overrideCount + 1
    end
  end
  return {
    isDefault = scheduler.defaultWeekPatternId == weekPatternId,
    overrideCount = overrideCount
  }
end

-- Build structured choices with duplicate labels disambiguated by display order, never by ID.
function FugSchedulerRuntime.labeledChoices(items)
  local choices = {}
  local labelCounts = {}
  local labelSeen = {}
  for _, item in ipairs(items or {}) do labelCounts[item.label] = (labelCounts[item.label] or 0) + 1 end
  for _, item in ipairs(items or {}) do
    labelSeen[item.label] = (labelSeen[item.label] or 0) + 1
    local text = item.label
    if labelCounts[item.label] > 1 then text = text .. " (" .. labelSeen[item.label] .. ")" end
    table.insert(choices, {Text = text, Id = item.id})
  end
  return choices, labelCounts
end

-- Return the disambiguated display text for one selected labeled item.
function FugSchedulerRuntime.labeledChoiceText(items, selected, labelCounts)
  if not selected then return "" end
  if not labelCounts or (labelCounts[selected.label] or 0) <= 1 then return selected.label end
  local ordinal = 0
  for _, item in ipairs(items or {}) do
    if item.label == selected.label then ordinal = ordinal + 1 end
    if item.id == selected.id then break end
  end
  return selected.label .. " (" .. ordinal .. ")"
end

-- Return warnings specific to the selected Week Pattern editor context.
function FugSchedulerRuntime.weekPatternContextWarning(scheduler, weekPattern)
  local labelMatches = 0
  for _, candidate in ipairs(scheduler.weekPatterns or {}) do
    if candidate.label == weekPattern.label then labelMatches = labelMatches + 1 end
  end
  if labelMatches > 1 then return "Duplicate Week Pattern label" end
  return ""
end

-- Refresh the Week Pattern list, label, references, and seven structured Day Pattern selectors.
function FugSchedulerRuntime.refreshWeekPatternEditor(message)
  if not FugSchedulerRuntime.activeSchedule then return end
  local scheduler = FugSchedulerRuntime.selectedScheduler()
  if not scheduler then return end

  FugSchedulerRuntime.updatingWeekPatternEditor = true
  local weekChoices, weekLabelCounts = FugSchedulerRuntime.labeledChoices(scheduler.weekPatterns)
  if Controls.WeekPatternSelect then Controls.WeekPatternSelect.Choices = weekChoices end

  local _, weekPattern = FugSchedulerRuntime.selectedWeekPattern()
  if weekPattern and Controls.WeekPatternSelect then
    Controls.WeekPatternSelect.String = FugSchedulerRuntime.encodeChoice(
      FugSchedulerRuntime.labeledChoiceText(scheduler.weekPatterns, weekPattern, weekLabelCounts),
      weekPattern.id
    )
  elseif Controls.WeekPatternSelect then
    Controls.WeekPatternSelect.String = ""
  end

  if Controls.WeekPatternLabel then Controls.WeekPatternLabel.String = weekPattern and weekPattern.label or "" end
  local references = weekPattern and FugSchedulerRuntime.weekPatternReferences(scheduler, weekPattern.id) or {isDefault = false, overrideCount = 0}
  local referenceSummary = "No Week Pattern"
  if weekPattern then
    if references.isDefault then
      referenceSummary = "Scheduler default; used by " .. references.overrideCount .. " Overrides"
    elseif references.overrideCount > 0 then
      referenceSummary = "Not default; used by " .. references.overrideCount .. " Overrides"
    else
      referenceSummary = "Not referenced"
    end
  end
  FugSchedulerRuntime.setText("WeekPatternReferences", referenceSummary)

  local dayChoices, dayLabelCounts = FugSchedulerRuntime.labeledChoices(scheduler.dayPatterns)
  for _, weekday in ipairs(FugSchedulerWeekdays) do
    local control = Controls[weekday.controlName]
    if control then
      control.Choices = dayChoices
      local dayPattern = weekPattern and scheduler._dayPatternsById[weekPattern.days[weekday.key]] or nil
      if dayPattern then
        control.String = FugSchedulerRuntime.encodeChoice(
          FugSchedulerRuntime.labeledChoiceText(scheduler.dayPatterns, dayPattern, dayLabelCounts),
          dayPattern.id
        )
      else
        control.String = ""
      end
      control.IsDisabled = not weekPattern
    end
  end

  FugSchedulerRuntime.setDisabled("WeekPatternLabel", not weekPattern)
  FugSchedulerRuntime.setDisabled("DuplicateWeekPattern", not weekPattern)
  FugSchedulerRuntime.setDisabled(
    "DeleteWeekPattern",
    not weekPattern or references.isDefault or references.overrideCount > 0 or #scheduler.weekPatterns <= 1
  )
  FugSchedulerRuntime.updatingWeekPatternEditor = false

  local contextWarning = weekPattern and FugSchedulerRuntime.weekPatternContextWarning(scheduler, weekPattern) or ""
  if message and contextWarning ~= "" then
    FugSchedulerRuntime.setText("WeekPatternEditorStatus", message .. " | " .. contextWarning)
  elseif message then
    FugSchedulerRuntime.setText("WeekPatternEditorStatus", message)
  elseif contextWarning ~= "" then
    FugSchedulerRuntime.setText("WeekPatternEditorStatus", contextWarning)
  end
end

-- Return the selected Week Pattern and its index from a persisted candidate model.
function FugSchedulerRuntime.candidateSelectedWeekPattern(candidate)
  local schedulerIndex = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
  if not schedulerIndex then return nil, nil, nil end
  local scheduler = candidate.schedulers[schedulerIndex]
  local selectedId = FugSchedulerRuntime.selectedWeekPatternIds[scheduler.id]
  for index, weekPattern in ipairs(scheduler.weekPatterns) do
    if weekPattern.id == selectedId then return scheduler, weekPattern, index end
  end
  return scheduler, nil, nil
end

-- Add a Week Pattern with a Scheduler-scoped UUID and the first Day Pattern assigned to every weekday.
function FugSchedulerRuntime.addWeekPattern()
  local scheduler = FugSchedulerRuntime.selectedScheduler()
  if not scheduler or not scheduler.dayPatterns[1] then return false end
  local existing = {}
  for _, weekPattern in ipairs(scheduler.weekPatterns) do existing[weekPattern.id] = true end
  local id = FugSchedulerRuntime.generateUuid(existing)
  local label = FugSchedulerRuntime.uniqueLabel(scheduler.weekPatterns, "New Week Pattern")
  local firstDayPatternId = scheduler.dayPatterns[1].id
  FugSchedulerRuntime.selectedWeekPatternIds[scheduler.id] = id

  return FugSchedulerRuntime.commitScheduleEdit("Week Pattern added", function(candidate)
    local schedulerIndex = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
    if not schedulerIndex then return false, "selected Scheduler no longer exists" end
    local days = {}
    for _, weekday in ipairs(FugSchedulerWeekdays) do days[weekday.key] = firstDayPatternId end
    table.insert(candidate.schedulers[schedulerIndex].weekPatterns, {id = id, label = label, days = days})
  end, nil, "WeekPatternEditorStatus")
end

-- Duplicate the selected Week Pattern with a fresh ID and independent weekday assignments.
function FugSchedulerRuntime.duplicateWeekPattern()
  local scheduler, source = FugSchedulerRuntime.selectedWeekPattern()
  if not source then return false end
  local existing = {}
  for _, weekPattern in ipairs(scheduler.weekPatterns) do existing[weekPattern.id] = true end
  local sourceId = source.id
  local id = FugSchedulerRuntime.generateUuid(existing)
  local label = FugSchedulerRuntime.uniqueLabel(scheduler.weekPatterns, source.label .. " Copy")
  FugSchedulerRuntime.selectedWeekPatternIds[scheduler.id] = id

  return FugSchedulerRuntime.commitScheduleEdit("Week Pattern duplicated", function(candidate)
    local schedulerIndex = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
    if not schedulerIndex then return false, "selected Scheduler no longer exists" end
    local candidateScheduler = candidate.schedulers[schedulerIndex]
    for index, weekPattern in ipairs(candidateScheduler.weekPatterns) do
      if weekPattern.id == sourceId then
        local duplicate = FugSchedulerRuntime.copyPersisted(weekPattern)
        duplicate.id = id
        duplicate.label = label
        table.insert(candidateScheduler.weekPatterns, index + 1, duplicate)
        return
      end
    end
    return false, "selected Week Pattern no longer exists"
  end, nil, "WeekPatternEditorStatus")
end

-- Delete only a non-default, unreferenced Week Pattern while retaining a neighboring selection.
function FugSchedulerRuntime.deleteWeekPattern()
  local scheduler, source = FugSchedulerRuntime.selectedWeekPattern()
  if not source then return false end
  local references = FugSchedulerRuntime.weekPatternReferences(scheduler, source.id)
  local message = nil
  if references.isDefault then
    message = "Delete rejected: Week Pattern is the Scheduler default"
  elseif references.overrideCount > 0 then
    message = "Delete rejected: Week Pattern is used by " .. references.overrideCount .. " Overrides"
  elseif #scheduler.weekPatterns <= 1 then
    message = "Delete rejected: at least one Week Pattern is required"
  end
  if message then
    FugSchedulerRuntime.logLine(message, LogLevel.ERROR)
    FugSchedulerRuntime.refreshWeekPatternEditor()
    FugSchedulerRuntime.setText("WeekPatternEditorStatus", message)
    return false
  end

  local sourceId = source.id
  local sourceIndex = nil
  for index, weekPattern in ipairs(scheduler.weekPatterns) do
    if weekPattern.id == source.id then sourceIndex = index break end
  end
  local nextIndex = math.min(sourceIndex or 1, #scheduler.weekPatterns - 1)
  local nextPattern = scheduler.weekPatterns[nextIndex]
  if nextPattern.id == source.id then nextPattern = scheduler.weekPatterns[nextIndex + 1] end
  FugSchedulerRuntime.selectedWeekPatternIds[scheduler.id] = nextPattern.id

  return FugSchedulerRuntime.commitScheduleEdit("Week Pattern deleted", function(candidate)
    local schedulerIndex = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
    if not schedulerIndex then return false, "selected Scheduler no longer exists" end
    local candidatePatterns = candidate.schedulers[schedulerIndex].weekPatterns
    for index, weekPattern in ipairs(candidatePatterns) do
      if weekPattern.id == sourceId then
        table.remove(candidatePatterns, index)
        return
      end
    end
    return false, "selected Week Pattern no longer exists"
  end, nil, "WeekPatternEditorStatus")
end

-- Return the selected Override in the current Scheduler, falling back to its first row.
function FugSchedulerRuntime.selectedOverride()
  local scheduler = FugSchedulerRuntime.selectedScheduler()
  if not scheduler then return nil, nil, nil end

  local selectedId = FugSchedulerRuntime.selectedOverrideIds[scheduler.id]
  if not selectedId and Controls.OverrideSelect then
    selectedId = FugSchedulerRuntime.choiceId(Controls.OverrideSelect.String)
  end
  for index, override in ipairs(scheduler.overrides or {}) do
    if override.id == selectedId then
      FugSchedulerRuntime.selectedOverrideIds[scheduler.id] = override.id
      return scheduler, override, index
    end
  end
  local override = scheduler.overrides and scheduler.overrides[1] or nil
  if override then FugSchedulerRuntime.selectedOverrideIds[scheduler.id] = override.id end
  return scheduler, override, override and 1 or nil
end

-- Return the selected Override and its index from a persisted candidate model.
function FugSchedulerRuntime.candidateSelectedOverride(candidate)
  local schedulerIndex = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
  if not schedulerIndex then return nil, nil, nil end
  local scheduler = candidate.schedulers[schedulerIndex]
  local selectedId = FugSchedulerRuntime.selectedOverrideIds[scheduler.id]
  for index, override in ipairs(scheduler.overrides or {}) do
    if override.id == selectedId then return scheduler, override, index end
  end
  return scheduler, nil, nil
end

-- Count the selected Override's same-type priority and enabled overlaps.
function FugSchedulerRuntime.overrideContext(scheduler, selected)
  local priority, typeCount, overlapCount, labelMatches = 0, 0, 0, 0
  for _, override in ipairs(scheduler.overrides or {}) do
    if override.label == selected.label then labelMatches = labelMatches + 1 end
    if override.type == selected.type then
      typeCount = typeCount + 1
      if override.id == selected.id then priority = typeCount end
      if override.id ~= selected.id and selected.enabled and override.enabled and
          FugSchedulerRuntime.dateRangesOverlap(selected, override) then
        overlapCount = overlapCount + 1
      end
    end
  end
  return priority, typeCount, overlapCount, labelMatches
end

-- Return a stable runtime-only key for the selected Override date buffer.
function FugSchedulerRuntime.overrideDateBufferKey(scheduler, override)
  if not scheduler or not override then return nil end
  return scheduler.id .. "\31" .. override.id
end

-- Ensure the narrow date edit buffer targets the selected Override and selected format.
function FugSchedulerRuntime.ensureOverrideDateBuffer(scheduler, override)
  if not scheduler or not override then
    FugSchedulerRuntime.overrideDateBuffer = nil
    return nil
  end
  local key = FugSchedulerRuntime.overrideDateBufferKey(scheduler, override)
  local format = FugSchedulerRuntime.dateFormatPreference()
  local buffer = FugSchedulerRuntime.overrideDateBuffer
  if not buffer or buffer.key ~= key or buffer.format ~= format then
    buffer = {
      key = key,
      format = format,
      startText = FugSchedulerRuntime.formatDisplayDate(override.startDate, format),
      endText = FugSchedulerRuntime.formatDisplayDate(override.endDate, format),
      startError = nil,
      endError = nil
    }
    FugSchedulerRuntime.overrideDateBuffer = buffer
  end
  return buffer
end

-- Refresh buffered date entry, long-form resolution, validation, and inclusive range summary controls.
function FugSchedulerRuntime.refreshOverrideDateDisplays(scheduler, override)
  local buffer = FugSchedulerRuntime.ensureOverrideDateBuffer(scheduler, override)
  if not override or not buffer then
    FugSchedulerRuntime.setText("OverrideStartDateLongForm", "")
    FugSchedulerRuntime.setText("OverrideStartDateValidation", "")
    FugSchedulerRuntime.setText("OverrideEndDateLongForm", "")
    FugSchedulerRuntime.setText("OverrideEndDateValidation", "")
    FugSchedulerRuntime.setText("OverrideRangeSummary", "No Override selected")
    return
  end

  if Controls.OverrideStartDate then Controls.OverrideStartDate.String = buffer.startText end
  if Controls.OverrideEndDate then Controls.OverrideEndDate.String = buffer.endText end
  FugSchedulerRuntime.setText(
    "OverrideStartDateLongForm",
    buffer.startError and "" or FugSchedulerRuntime.formatLongDate(override.startDate)
  )
  FugSchedulerRuntime.setText("OverrideStartDateValidation", buffer.startError or "")
  FugSchedulerRuntime.setText(
    "OverrideEndDateLongForm",
    buffer.endError and "" or FugSchedulerRuntime.formatLongDate(override.endDate)
  )
  FugSchedulerRuntime.setText("OverrideEndDateValidation", buffer.endError or "")

  local days = FugSchedulerRuntime.inclusiveRangeDays(override.startDate, override.endDate) or 0
  FugSchedulerRuntime.setText("OverrideRangeSummary", string.format(
    "%d day%s inclusive\n%s – %s",
    days,
    days == 1 and "" or "s",
    FugSchedulerRuntime.formatLongDate(override.startDate),
    FugSchedulerRuntime.formatLongDate(override.endDate)
  ))
end

-- Keep invalid date text visible without changing the active model or resolver state.
function FugSchedulerRuntime.rejectBufferedOverrideDate(field, message)
  local scheduler, override = FugSchedulerRuntime.selectedOverride()
  local buffer = FugSchedulerRuntime.ensureOverrideDateBuffer(scheduler, override)
  if not buffer then return false end
  if field == "start" then buffer.startError = message else buffer.endError = message end
  FugSchedulerRuntime.updatingOverrideEditor = true
  FugSchedulerRuntime.refreshOverrideDateDisplays(scheduler, override)
  FugSchedulerRuntime.updatingOverrideEditor = false
  local fieldLabel = field == "start" and "Start date" or "End date"
  FugSchedulerRuntime.setText("OverrideEditorStatus", fieldLabel .. ": " .. message)
  return false
end

-- Commit a complete canonical Override range through the existing atomic transaction path.
function FugSchedulerRuntime.commitOverrideRange(description, startDate, endDate)
  FugSchedulerRuntime.overrideDateBuffer = nil
  return FugSchedulerRuntime.commitScheduleEdit(description, function(candidate)
    local _, override = FugSchedulerRuntime.candidateSelectedOverride(candidate)
    if not override then return false, "selected Override no longer exists" end
    override.startDate = startDate
    override.endDate = endDate
  end, nil, "OverrideEditorStatus")
end

-- Apply buffered Start text while preserving the existing inclusive range duration.
function FugSchedulerRuntime.editOverrideStartDate(dateText)
  local scheduler, override = FugSchedulerRuntime.selectedOverride()
  if not override then return FugSchedulerRuntime.rejectBufferedOverrideDate("start", "No Override is selected") end
  local buffer = FugSchedulerRuntime.ensureOverrideDateBuffer(scheduler, override)
  buffer.startText = dateText
  buffer.startError = nil
  local startDate = FugSchedulerRuntime.parseDisplayDate(dateText, buffer.format)
  if not startDate then
    return FugSchedulerRuntime.rejectBufferedOverrideDate("start", "Invalid date")
  end
  local durationOffset = FugSchedulerRuntime.calendarDayDifference(override.startDate, override.endDate)
  local endDate = durationOffset and FugSchedulerRuntime.shiftDate(startDate, durationOffset) or nil
  if not endDate then return FugSchedulerRuntime.rejectBufferedOverrideDate("start", "Invalid date") end
  return FugSchedulerRuntime.commitOverrideRange("Override range start updated", startDate, endDate)
end

-- Apply buffered End text only when it resolves on or after the persisted Start date.
function FugSchedulerRuntime.editOverrideEndDate(dateText)
  local scheduler, override = FugSchedulerRuntime.selectedOverride()
  if not override then return FugSchedulerRuntime.rejectBufferedOverrideDate("end", "No Override is selected") end
  local buffer = FugSchedulerRuntime.ensureOverrideDateBuffer(scheduler, override)
  buffer.endText = dateText
  buffer.endError = nil
  local endDate = FugSchedulerRuntime.parseDisplayDate(dateText, buffer.format)
  if not endDate then return FugSchedulerRuntime.rejectBufferedOverrideDate("end", "Invalid date") end
  if endDate < override.startDate then
    return FugSchedulerRuntime.rejectBufferedOverrideDate("end", "End date must not be before Start date")
  end
  return FugSchedulerRuntime.commitOverrideRange("Override range end updated", override.startDate, endDate)
end

-- Move Start by whole calendar days while preserving the complete range duration.
function FugSchedulerRuntime.shiftOverrideStart(dayOffset)
  local _, override = FugSchedulerRuntime.selectedOverride()
  if not override then
    FugSchedulerRuntime.setText("OverrideEditorStatus", "Start date change rejected: no Override is selected")
    return false
  end
  local startDate = FugSchedulerRuntime.shiftDate(override.startDate, dayOffset)
  local endDate = FugSchedulerRuntime.shiftDate(override.endDate, dayOffset)
  if not startDate or not endDate then
    FugSchedulerRuntime.setText("OverrideEditorStatus", "Start date change rejected: invalid persisted range")
    return false
  end
  return FugSchedulerRuntime.commitOverrideRange("Override Start date shifted", startDate, endDate)
end

-- Change the selected range duration by moving only its End date by whole calendar days.
function FugSchedulerRuntime.shiftOverrideRange(dayOffset)
  local _, override = FugSchedulerRuntime.selectedOverride()
  if not override then
    FugSchedulerRuntime.setText("OverrideEditorStatus", "Duration change rejected: no Override is selected")
    return false
  end
  local endDate = FugSchedulerRuntime.shiftDate(override.endDate, dayOffset)
  if not endDate then
    FugSchedulerRuntime.setText("OverrideEditorStatus", "Duration change rejected: invalid persisted range")
    return false
  end
  if endDate < override.startDate then
    FugSchedulerRuntime.refreshOverrideEditor()
    FugSchedulerRuntime.setText("OverrideEditorStatus", "Duration change rejected: range is already 1 day")
    return false
  end
  local description = dayOffset < 0 and "Override duration shortened" or "Override duration extended"
  return FugSchedulerRuntime.commitOverrideRange(description, override.startDate, endDate)
end

-- Move the selected range to today's Core-local date while preserving duration.
function FugSchedulerRuntime.setOverrideRangeToday()
  local _, override = FugSchedulerRuntime.selectedOverride()
  if not override then
    FugSchedulerRuntime.setText("OverrideEditorStatus", "Today rejected: no Override is selected")
    return false
  end
  local durationOffset = FugSchedulerRuntime.calendarDayDifference(override.startDate, override.endDate)
  local startDate = os.date("%Y-%m-%d")
  local endDate = durationOffset and FugSchedulerRuntime.shiftDate(startDate, durationOffset) or nil
  if not endDate then
    FugSchedulerRuntime.setText("OverrideEditorStatus", "Today rejected: invalid persisted range")
    return false
  end
  return FugSchedulerRuntime.commitOverrideRange("Override range moved to Today", startDate, endDate)
end

-- Collapse the selected range to one inclusive calendar date.
function FugSchedulerRuntime.setOverrideRangeOneDay()
  local _, override = FugSchedulerRuntime.selectedOverride()
  if not override then
    FugSchedulerRuntime.setText("OverrideEditorStatus", "1 Day rejected: no Override is selected")
    return false
  end
  return FugSchedulerRuntime.commitOverrideRange("Override range set to 1 Day", override.startDate, override.startDate)
end

-- Refresh the Override list, detail controls, ordering state, and warning summary.
function FugSchedulerRuntime.refreshOverrideEditor(message)
  if not FugSchedulerRuntime.activeSchedule then return end
  local scheduler = FugSchedulerRuntime.selectedScheduler()
  if not scheduler then return end

  FugSchedulerRuntime.updatingOverrideEditor = true
  local overrideChoices, overrideLabelCounts = FugSchedulerRuntime.labeledChoices(scheduler.overrides)
  if Controls.OverrideSelect then Controls.OverrideSelect.Choices = overrideChoices end

  local _, override, overrideIndex = FugSchedulerRuntime.selectedOverride()
  if override and Controls.OverrideSelect then
    Controls.OverrideSelect.String = FugSchedulerRuntime.encodeChoice(
      FugSchedulerRuntime.labeledChoiceText(scheduler.overrides, override, overrideLabelCounts),
      override.id
    )
  elseif Controls.OverrideSelect then
    Controls.OverrideSelect.String = ""
  end

  if Controls.OverrideLabel then Controls.OverrideLabel.String = override and override.label or "" end
  if Controls.OverrideEnabled then Controls.OverrideEnabled.Boolean = override and override.enabled or false end
  FugSchedulerRuntime.refreshOverrideDateDisplays(scheduler, override)

  if Controls.OverrideType then
    Controls.OverrideType.Choices = {
      {Text = "Day Pattern", Id = "DayPattern"},
      {Text = "Week Pattern", Id = "WeekPattern"}
    }
    if override then
      local typeText = override.type == "WeekPattern" and "Week Pattern" or "Day Pattern"
      Controls.OverrideType.String = FugSchedulerRuntime.encodeChoice(typeText, override.type)
    else
      Controls.OverrideType.String = ""
    end
  end

  if Controls.OverridePattern then
    local patterns = override and (override.type == "WeekPattern" and scheduler.weekPatterns or scheduler.dayPatterns) or {}
    local patternChoices, patternLabelCounts = FugSchedulerRuntime.labeledChoices(patterns)
    Controls.OverridePattern.Choices = patternChoices
    local pattern = nil
    if override then
      pattern = override.type == "WeekPattern" and scheduler._weekPatternsById[override.patternId]
        or scheduler._dayPatternsById[override.patternId]
    end
    Controls.OverridePattern.String = pattern and FugSchedulerRuntime.encodeChoice(
      FugSchedulerRuntime.labeledChoiceText(patterns, pattern, patternLabelCounts),
      pattern.id
    ) or ""
  end

  local contextWarning = ""
  if override then
    local priority, typeCount, overlapCount, labelMatches = FugSchedulerRuntime.overrideContext(scheduler, override)
    local typeLabel = override.type == "WeekPattern" and "Week Pattern" or "Day Pattern"
    local stateSummary = string.format("Priority %d of %d; %s", priority, typeCount, override.enabled and "enabled" or "disabled")
    local overlapSummary
    if not override.enabled then
      overlapSummary = "Disabled; no active overlaps"
    elseif overlapCount > 0 then
      overlapSummary = string.format("Overlaps %d enabled %s Override%s", overlapCount, typeLabel, overlapCount == 1 and "" or "s")
    else
      overlapSummary = "No enabled same-type overlaps"
    end
    FugSchedulerRuntime.setText("OverrideSummary", stateSummary .. " | " .. overlapSummary)
    if labelMatches > 1 then contextWarning = "Duplicate Override label" end
  else
    FugSchedulerRuntime.setText("OverrideSummary", "No Overrides configured")
  end

  local noOverride = override == nil
  FugSchedulerRuntime.setDisabled("OverrideSelect", noOverride)
  FugSchedulerRuntime.setDisabled("OverrideLabel", noOverride)
  FugSchedulerRuntime.setDisabled("OverrideEnabled", noOverride)
  FugSchedulerRuntime.setDisabled("OverrideType", noOverride)
  FugSchedulerRuntime.setDisabled("OverrideStartDate", noOverride)
  FugSchedulerRuntime.setDisabled("OverrideEndDate", noOverride)
  FugSchedulerRuntime.setDisabled("OverridePattern", noOverride)
  local durationOffset = override and FugSchedulerRuntime.calendarDayDifference(override.startDate, override.endDate) or nil
  FugSchedulerRuntime.setDisabled("SetOverrideRangeToday", noOverride)
  FugSchedulerRuntime.setDisabled("ShiftOverrideStartBackDay", noOverride)
  FugSchedulerRuntime.setDisabled("ShiftOverrideStartForwardDay", noOverride)
  FugSchedulerRuntime.setDisabled("ShiftOverrideStartBackWeek", noOverride)
  FugSchedulerRuntime.setDisabled("ShiftOverrideStartForwardWeek", noOverride)
  FugSchedulerRuntime.setDisabled("SetOverrideRangeOneDay", noOverride)
  FugSchedulerRuntime.setDisabled("ShiftOverrideRangeBack", noOverride or durationOffset == 0)
  FugSchedulerRuntime.setDisabled("ShiftOverrideRangeForward", noOverride)
  FugSchedulerRuntime.setDisabled("ShiftOverrideEndBackWeek", noOverride or not durationOffset or durationOffset < 7)
  FugSchedulerRuntime.setDisabled("ShiftOverrideEndForwardWeek", noOverride)
  FugSchedulerRuntime.setDisabled("DuplicateOverride", noOverride)
  FugSchedulerRuntime.setDisabled("DeleteOverride", noOverride)
  FugSchedulerRuntime.setDisabled("MoveOverrideUp", noOverride or overrideIndex <= 1)
  FugSchedulerRuntime.setDisabled("MoveOverrideDown", noOverride or overrideIndex >= #scheduler.overrides)
  FugSchedulerRuntime.updatingOverrideEditor = false

  if message and contextWarning ~= "" then
    FugSchedulerRuntime.setText("OverrideEditorStatus", message .. " | " .. contextWarning)
  elseif message then
    FugSchedulerRuntime.setText("OverrideEditorStatus", message)
  elseif contextWarning ~= "" then
    FugSchedulerRuntime.setText("OverrideEditorStatus", contextWarning)
  end
end

-- Add an immediately valid disabled Day Pattern Override using today's Core-local date.
function FugSchedulerRuntime.addOverride()
  local scheduler = FugSchedulerRuntime.selectedScheduler()
  if not scheduler or not scheduler.dayPatterns[1] then return false end
  local existing = {}
  for _, override in ipairs(scheduler.overrides or {}) do existing[override.id] = true end
  local id = FugSchedulerRuntime.generateUuid(existing)
  local label = FugSchedulerRuntime.uniqueLabel(scheduler.overrides, "New Override")
  local dateText = os.date("%Y-%m-%d")
  local patternId = scheduler.dayPatterns[1].id
  FugSchedulerRuntime.selectedOverrideIds[scheduler.id] = id

  return FugSchedulerRuntime.commitScheduleEdit("Override added", function(candidate)
    local schedulerIndex = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
    if not schedulerIndex then return false, "selected Scheduler no longer exists" end
    table.insert(candidate.schedulers[schedulerIndex].overrides, {
      id = id,
      label = label,
      enabled = false,
      type = "DayPattern",
      startDate = dateText,
      endDate = dateText,
      patternId = patternId
    })
  end, nil, "OverrideEditorStatus")
end

-- Duplicate the selected Override beside its source with an independent ID and fields.
function FugSchedulerRuntime.duplicateOverride()
  local scheduler, source = FugSchedulerRuntime.selectedOverride()
  if not source then return false end
  local existing = {}
  for _, override in ipairs(scheduler.overrides or {}) do existing[override.id] = true end
  local sourceId = source.id
  local id = FugSchedulerRuntime.generateUuid(existing)
  local label = FugSchedulerRuntime.uniqueLabel(scheduler.overrides, source.label .. " Copy")
  FugSchedulerRuntime.selectedOverrideIds[scheduler.id] = id

  return FugSchedulerRuntime.commitScheduleEdit("Override duplicated", function(candidate)
    local candidateScheduler = candidate.schedulers[FugSchedulerRuntime.selectedSchedulerIndex(candidate)]
    if not candidateScheduler then return false, "selected Scheduler no longer exists" end
    for index, override in ipairs(candidateScheduler.overrides) do
      if override.id == sourceId then
        local duplicate = FugSchedulerRuntime.copyPersisted(override)
        duplicate.id = id
        duplicate.label = label
        duplicate.enabled = false
        table.insert(candidateScheduler.overrides, index + 1, duplicate)
        return
      end
    end
    return false, "selected Override no longer exists"
  end, nil, "OverrideEditorStatus")
end

-- Delete the selected Override and retain the nearest neighboring selection.
function FugSchedulerRuntime.deleteOverride()
  local scheduler, source, sourceIndex = FugSchedulerRuntime.selectedOverride()
  if not source then
    local message = "Delete rejected: no Override is selected"
    FugSchedulerRuntime.setText("OverrideEditorStatus", message)
    return false
  end
  local nextOverride = nil
  if #scheduler.overrides > 1 then
    nextOverride = scheduler.overrides[math.min(sourceIndex, #scheduler.overrides - 1)]
    if nextOverride.id == source.id then nextOverride = scheduler.overrides[sourceIndex + 1] end
  end
  FugSchedulerRuntime.selectedOverrideIds[scheduler.id] = nextOverride and nextOverride.id or nil
  local sourceId = source.id

  return FugSchedulerRuntime.commitScheduleEdit("Override deleted", function(candidate)
    local candidateScheduler = candidate.schedulers[FugSchedulerRuntime.selectedSchedulerIndex(candidate)]
    if not candidateScheduler then return false, "selected Scheduler no longer exists" end
    for index, override in ipairs(candidateScheduler.overrides) do
      if override.id == sourceId then
        table.remove(candidateScheduler.overrides, index)
        return
      end
    end
    return false, "selected Override no longer exists"
  end, nil, "OverrideEditorStatus")
end

-- Move the selected complete Override object by one persisted array row.
function FugSchedulerRuntime.moveOverride(offset)
  local scheduler, override, index = FugSchedulerRuntime.selectedOverride()
  if not override then return false end
  local targetIndex = index + offset
  if targetIndex < 1 or targetIndex > #scheduler.overrides then
    local message = "Move rejected: Override is already at the boundary"
    FugSchedulerRuntime.refreshOverrideEditor()
    FugSchedulerRuntime.setText("OverrideEditorStatus", message)
    return false
  end

  return FugSchedulerRuntime.commitScheduleEdit("Override moved", function(candidate)
    local _, _, candidateIndex = FugSchedulerRuntime.candidateSelectedOverride(candidate)
    if not candidateIndex then return false, "selected Override no longer exists" end
    local candidateScheduler = candidate.schedulers[FugSchedulerRuntime.selectedSchedulerIndex(candidate)]
    local moved = table.remove(candidateScheduler.overrides, candidateIndex)
    table.insert(candidateScheduler.overrides, candidateIndex + offset, moved)
  end, nil, "OverrideEditorStatus")
end

-- Return the selected Day Pattern and its index from a persisted candidate model.
function FugSchedulerRuntime.candidateSelectedDayPattern(candidate)
  local schedulerIndex = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
  if not schedulerIndex then return nil, nil, nil end
  local scheduler = candidate.schedulers[schedulerIndex]
  local selectedId = FugSchedulerRuntime.selectedDayPatternIds[scheduler.id]
  for index, dayPattern in ipairs(scheduler.dayPatterns) do
    if dayPattern.id == selectedId then return scheduler, dayPattern, index end
  end
  return scheduler, nil, nil
end

-- Return the selected Event and its persisted index from a candidate model.
function FugSchedulerRuntime.candidateSelectedEvent(candidate)
  local scheduler, dayPattern = FugSchedulerRuntime.candidateSelectedDayPattern(candidate)
  if not dayPattern then return scheduler, dayPattern, nil, nil end
  local selectedId = FugSchedulerRuntime.selectedEventIds[scheduler.id]
  for index, event in ipairs(dayPattern.events) do
    if event.id == selectedId then return scheduler, dayPattern, event, index end
  end
  return scheduler, dayPattern, nil, nil
end

-- Add an empty Day Pattern with a Scheduler-scoped UUID and select it.
function FugSchedulerRuntime.addDayPattern()
  local scheduler = FugSchedulerRuntime.selectedScheduler()
  if not scheduler then return false end
  local existing = {}
  for _, dayPattern in ipairs(scheduler.dayPatterns) do existing[dayPattern.id] = true end
  local id = FugSchedulerRuntime.generateUuid(existing)
  local label = FugSchedulerRuntime.uniqueLabel(scheduler.dayPatterns, "New Day Pattern")
  FugSchedulerRuntime.selectedDayPatternIds[scheduler.id] = id
  FugSchedulerRuntime.selectedEventIds[scheduler.id] = nil

  return FugSchedulerRuntime.commitScheduleEdit("Day Pattern added", function(candidate)
    local schedulerIndex = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
    if not schedulerIndex then return false, "selected Scheduler no longer exists" end
    table.insert(candidate.schedulers[schedulerIndex].dayPatterns, {id = id, label = label, events = {}})
  end, nil, "DayPatternEditorStatus")
end

-- Duplicate a Day Pattern with fresh Day Pattern and Scheduler-scoped Event UUIDs.
function FugSchedulerRuntime.duplicateDayPattern()
  local scheduler, source = FugSchedulerRuntime.selectedDayPattern()
  if not source then return false end

  local dayPatternIds = {}
  local eventIds = {}
  for _, dayPattern in ipairs(scheduler.dayPatterns) do
    dayPatternIds[dayPattern.id] = true
    for _, event in ipairs(dayPattern.events) do eventIds[event.id] = true end
  end
  local sourceId = source.id
  local dayPatternId = FugSchedulerRuntime.generateUuid(dayPatternIds)
  local eventIdMap = {}
  for _, event in ipairs(source.events) do
    local eventId = FugSchedulerRuntime.generateUuid(eventIds)
    eventIds[eventId] = true
    eventIdMap[event.id] = eventId
  end
  local label = FugSchedulerRuntime.uniqueLabel(scheduler.dayPatterns, source.label .. " Copy")
  FugSchedulerRuntime.selectedDayPatternIds[scheduler.id] = dayPatternId
  FugSchedulerRuntime.selectedEventIds[scheduler.id] = source.events[1] and eventIdMap[source.events[1].id] or nil

  return FugSchedulerRuntime.commitScheduleEdit("Day Pattern duplicated", function(candidate)
    local schedulerIndex = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
    if not schedulerIndex then return false, "selected Scheduler no longer exists" end
    local candidateScheduler = candidate.schedulers[schedulerIndex]
    local dayPattern, sourceIndex = nil, nil
    for index, candidatePattern in ipairs(candidateScheduler.dayPatterns) do
      if candidatePattern.id == sourceId then dayPattern, sourceIndex = candidatePattern, index break end
    end
    if not sourceIndex then return false, "selected Day Pattern no longer exists" end
    local duplicate = FugSchedulerRuntime.copyPersisted(dayPattern)
    duplicate.id = dayPatternId
    duplicate.label = label
    for _, event in ipairs(duplicate.events) do event.id = eventIdMap[event.id] end
    table.insert(candidateScheduler.dayPatterns, sourceIndex + 1, duplicate)
  end, nil, "DayPatternEditorStatus")
end

-- Delete only an unreferenced Day Pattern and retain a neighboring selection.
function FugSchedulerRuntime.deleteDayPattern()
  local scheduler, source = FugSchedulerRuntime.selectedDayPattern()
  if not source then return false end
  local references = FugSchedulerRuntime.dayPatternReferences(scheduler, source.id)
  if references.total > 0 then
    local message = string.format(
      "Delete rejected: Day Pattern is used by %d weekdays and %d Overrides",
      references.weekdayCount,
      references.overrideCount
    )
    FugSchedulerRuntime.logLine(message, LogLevel.ERROR)
    FugSchedulerRuntime.refreshDayPatternEditor()
    FugSchedulerRuntime.setText("DayPatternEditorStatus", message)
    return false
  end
  if #scheduler.dayPatterns <= 1 then
    local message = "Delete rejected: at least one Day Pattern is required"
    FugSchedulerRuntime.setText("DayPatternEditorStatus", message)
    return false
  end

  local sourceId = source.id
  local sourceIndex = nil
  for index, dayPattern in ipairs(scheduler.dayPatterns) do
    if dayPattern.id == source.id then sourceIndex = index break end
  end
  local nextIndex = math.min(sourceIndex or 1, #scheduler.dayPatterns - 1)
  local nextPattern = scheduler.dayPatterns[nextIndex]
  if nextPattern.id == source.id then nextPattern = scheduler.dayPatterns[nextIndex + 1] end
  FugSchedulerRuntime.selectedDayPatternIds[scheduler.id] = nextPattern.id
  FugSchedulerRuntime.selectedEventIds[scheduler.id] = nextPattern.events[1] and nextPattern.events[1].id or nil

  return FugSchedulerRuntime.commitScheduleEdit("Day Pattern deleted", function(candidate)
    local schedulerIndex = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
    if not schedulerIndex then return false, "selected Scheduler no longer exists" end
    local candidatePatterns = candidate.schedulers[schedulerIndex].dayPatterns
    for index, dayPattern in ipairs(candidatePatterns) do
      if dayPattern.id == sourceId then
        table.remove(candidatePatterns, index)
        return
      end
    end
    return false, "selected Day Pattern no longer exists"
  end, nil, "DayPatternEditorStatus")
end

-- Return the first unused HH:MM value in one Day Pattern.
function FugSchedulerRuntime.firstAvailableEventTime(dayPattern)
  local used = {}
  for _, event in ipairs(dayPattern.events or {}) do used[event.time] = true end
  for minutes = 0, 1439 do
    local timeText = string.format("%02d:%02d", math.floor(minutes / 60), minutes % 60)
    if not used[timeText] then return timeText end
  end
  return "00:00"
end

-- Add an empty Event with a Scheduler-scoped UUID and select it.
function FugSchedulerRuntime.addEvent()
  local scheduler, dayPattern = FugSchedulerRuntime.selectedDayPattern()
  if not dayPattern then return false end
  local existing = {}
  for _, candidate in ipairs(scheduler.dayPatterns) do
    for _, event in ipairs(candidate.events) do existing[event.id] = true end
  end
  local id = FugSchedulerRuntime.generateUuid(existing)
  local label = FugSchedulerRuntime.uniqueLabel(dayPattern.events, "New Event")
  local timeText = FugSchedulerRuntime.firstAvailableEventTime(dayPattern)
  FugSchedulerRuntime.selectedEventIds[scheduler.id] = id

  return FugSchedulerRuntime.commitScheduleEdit("Event added", function(candidate)
    local _, selectedDayPattern = FugSchedulerRuntime.candidateSelectedDayPattern(candidate)
    if not selectedDayPattern then return false, "selected Day Pattern no longer exists" end
    table.insert(selectedDayPattern.events, {id = id, label = label, time = timeText, actions = {}})
  end, nil, "DayPatternEditorStatus")
end

-- Duplicate the selected Event with a fresh Scheduler-scoped UUID.
function FugSchedulerRuntime.duplicateEvent()
  local scheduler, _, source = FugSchedulerRuntime.selectedEvent()
  if not source then return false end
  local existing = {}
  for _, candidate in ipairs(scheduler.dayPatterns) do
    for _, event in ipairs(candidate.events) do existing[event.id] = true end
  end
  local sourceId = source.id
  local dayPatternId = FugSchedulerRuntime.selectedDayPatternIds[scheduler.id]
  local id = FugSchedulerRuntime.generateUuid(existing)
  FugSchedulerRuntime.selectedEventIds[scheduler.id] = id

  return FugSchedulerRuntime.commitScheduleEdit("Event duplicated", function(candidate)
    local schedulerIndex = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
    if not schedulerIndex then return false, "selected Scheduler no longer exists" end
    for _, candidatePattern in ipairs(candidate.schedulers[schedulerIndex].dayPatterns) do
      if candidatePattern.id == dayPatternId then
        for index, event in ipairs(candidatePattern.events) do
          if event.id == sourceId then
            local duplicate = FugSchedulerRuntime.copyPersisted(event)
            duplicate.id = id
            duplicate.label = FugSchedulerRuntime.uniqueLabel(candidatePattern.events, event.label .. " Copy")
            table.insert(candidatePattern.events, index + 1, duplicate)
            return
          end
        end
      end
    end
    return false, "selected Event no longer exists"
  end, nil, "DayPatternEditorStatus")
end

-- Delete the selected Event; empty Day Patterns remain valid.
function FugSchedulerRuntime.deleteEvent()
  local scheduler, dayPattern, source = FugSchedulerRuntime.selectedEvent()
  if not source then return false end
  local sourceId = source.id
  local dayPatternId = dayPattern.id
  local sourceIndex = nil
  for index, event in ipairs(dayPattern.events) do
    if event.id == source.id then sourceIndex = index break end
  end
  local nextEvent = nil
  if #dayPattern.events > 1 then
    local nextIndex = math.min(sourceIndex or 1, #dayPattern.events - 1)
    nextEvent = dayPattern.events[nextIndex]
    if nextEvent.id == source.id then nextEvent = dayPattern.events[nextIndex + 1] end
  end
  FugSchedulerRuntime.selectedEventIds[scheduler.id] = nextEvent and nextEvent.id or nil

  return FugSchedulerRuntime.commitScheduleEdit("Event deleted", function(candidate)
    local schedulerIndex = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
    if not schedulerIndex then return false, "selected Scheduler no longer exists" end
    for _, candidatePattern in ipairs(candidate.schedulers[schedulerIndex].dayPatterns) do
      if candidatePattern.id == dayPatternId then
        for index, event in ipairs(candidatePattern.events) do
          if event.id == sourceId then
            table.remove(candidatePattern.events, index)
            return
          end
        end
      end
    end
    return false, "selected Event no longer exists"
  end, nil, "DayPatternEditorStatus")
end

-- Apply one validated option edit to the selected Event Action assignment.
function FugSchedulerRuntime.updateSelectedEventAction(description, editFunction)
  local _, event, eventAction, index = FugSchedulerRuntime.selectedEventAction()
  if not eventAction or not index then
    FugSchedulerRuntime.refreshDayPatternEditor("Edit rejected: select an Event Action first")
    return false
  end

  return FugSchedulerRuntime.commitScheduleEdit(description, function(candidate)
    local _, _, selectedEvent = FugSchedulerRuntime.candidateSelectedEvent(candidate)
    if not selectedEvent or not selectedEvent.actions[index] then
      return false, "selected Event Action no longer exists"
    end
    return editFunction(selectedEvent.actions[index])
  end, nil, "DayPatternEditorStatus")
end

-- Add a disabled Event Action using the first registered Action and select the new row for editing.
function FugSchedulerRuntime.addEventAction()
  local scheduler, _, event = FugSchedulerRuntime.selectedEvent()
  if not event then return false end
  local action = FugSchedulerRuntime.orderedActions[1]
  if not action then
    local message = "Add rejected: no registered Actions are available"
    FugSchedulerRuntime.setText("DayPatternEditorStatus", message)
    return false
  end
  local key = FugSchedulerRuntime.eventActionSelectionKey(scheduler, event)
  FugSchedulerRuntime.selectedEventActionIndexes[key] = #event.actions + 1
  local defaults = action.defaults or {}

  return FugSchedulerRuntime.commitScheduleEdit("Event Action added", function(candidate)
    local _, _, selectedEvent = FugSchedulerRuntime.candidateSelectedEvent(candidate)
    if not selectedEvent then return false, "selected Event no longer exists" end
    table.insert(selectedEvent.actions, {
      actionId = action.id,
      enabled = false,
      oneShot = defaults.oneShot == true,
      fireOnStartup = defaults.fireOnStartup == true,
      fireOnResume = defaults.fireOnResume == true,
      repeatSeconds = defaults.repeatSeconds
    })
  end, nil, "DayPatternEditorStatus")
end

-- Delete the selected Event Action assignment and retain a neighboring row selection.
function FugSchedulerRuntime.deleteEventAction()
  local scheduler, event, index = FugSchedulerRuntime.selectedEventActionIndex()
  if not index then return false end
  local key = FugSchedulerRuntime.eventActionSelectionKey(scheduler, event)
  FugSchedulerRuntime.selectedEventActionIndexes[key] = (#event.actions > 1) and math.min(index, #event.actions - 1) or nil

  return FugSchedulerRuntime.commitScheduleEdit("Event Action deleted", function(candidate)
    local _, _, selectedEvent = FugSchedulerRuntime.candidateSelectedEvent(candidate)
    if not selectedEvent or not selectedEvent.actions[index] then return false, "selected Event Action no longer exists" end
    table.remove(selectedEvent.actions, index)
  end, nil, "DayPatternEditorStatus")
end

-- Move the selected Event Action assignment by one row while preserving all assignment fields.
function FugSchedulerRuntime.moveEventAction(offset)
  local scheduler, event, index = FugSchedulerRuntime.selectedEventActionIndex()
  if not index then return false end
  local targetIndex = index + offset
  if targetIndex < 1 or targetIndex > #event.actions then return false end
  local key = FugSchedulerRuntime.eventActionSelectionKey(scheduler, event)
  FugSchedulerRuntime.selectedEventActionIndexes[key] = targetIndex

  return FugSchedulerRuntime.commitScheduleEdit("Event Action moved", function(candidate)
    local _, _, selectedEvent = FugSchedulerRuntime.candidateSelectedEvent(candidate)
    if not selectedEvent or not selectedEvent.actions[index] then return false, "selected Event Action no longer exists" end
    local assignment = table.remove(selectedEvent.actions, index)
    table.insert(selectedEvent.actions, targetIndex, assignment)
  end, nil, "DayPatternEditorStatus")
end

-- Add a minimal valid unassigned Scheduler Definition and select it after commit.
function FugSchedulerRuntime.addScheduler()
  local existing = {}
  for _, scheduler in ipairs(FugSchedulerRuntime.activeSchedule.schedulers) do existing[scheduler.id] = true end
  local id = FugSchedulerRuntime.generateUuid(existing)
  return FugSchedulerRuntime.commitScheduleEdit("Scheduler Definition " .. id .. " added", function(candidate)
    table.insert(candidate.schedulers, FugSchedulerRuntime.newScheduler(id, "New Scheduler Definition"))
  end, id)
end

-- Duplicate the selected Scheduler while assigning a new root-scoped Scheduler ID.
function FugSchedulerRuntime.duplicateScheduler()
  local source = FugSchedulerRuntime.selectedScheduler()
  if not source then return false end

  local existing = {}
  for _, scheduler in ipairs(FugSchedulerRuntime.activeSchedule.schedulers) do existing[scheduler.id] = true end
  local id = FugSchedulerRuntime.generateUuid(existing)
  return FugSchedulerRuntime.commitScheduleEdit("Scheduler " .. source.id .. " duplicated as " .. id, function(candidate)
    local index = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
    if not index then return false, "selected Scheduler no longer exists" end
    local duplicate = FugSchedulerRuntime.copyPersisted(candidate.schedulers[index])
    duplicate.id = id
    duplicate.label = duplicate.label .. " Copy"
    table.insert(candidate.schedulers, index + 1, duplicate)
  end, id)
end

-- Delete an unassigned Scheduler Definition, retaining at least one library entry.
function FugSchedulerRuntime.deleteScheduler()
  local source = FugSchedulerRuntime.selectedScheduler()
  if not source then return false end
  local assignedSlot = FugSchedulerRuntime.activeSchedule._assignedSlotBySchedulerId[source.id]
  if assignedSlot then
    local message = "Delete rejected: assigned to Scheduler Slot " .. assignedSlot .. "; unassign it first"
    FugSchedulerRuntime.setText("SchedulerDefinitionEditorStatus", message)
    FugSchedulerRuntime.logLine(message, LogLevel.ERROR)
    FugSchedulerRuntime.refreshSchedulerEditor()
    return false
  end
  if #FugSchedulerRuntime.activeSchedule.schedulers <= 1 then
    local message = "Delete rejected: at least one Scheduler Definition is required"
    FugSchedulerRuntime.setText("SchedulerDefinitionEditorStatus", message)
    FugSchedulerRuntime.logLine(message, LogLevel.ERROR)
    FugSchedulerRuntime.refreshSchedulerEditor()
    return false
  end

  local currentIndex = FugSchedulerRuntime.selectedSchedulerIndex(FugSchedulerRuntime.activeSchedule)
  local nextIndex = math.min(currentIndex or 1, #FugSchedulerRuntime.activeSchedule.schedulers - 1)
  local selectedAfterDelete = FugSchedulerRuntime.activeSchedule.schedulers[nextIndex].id
  if selectedAfterDelete == source.id then
    selectedAfterDelete = FugSchedulerRuntime.activeSchedule.schedulers[nextIndex + 1].id
  end

  return FugSchedulerRuntime.commitScheduleEdit("Scheduler Definition " .. source.id .. " deleted", function(candidate)
    local index = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
    if not index then return false, "selected Scheduler no longer exists" end
    table.remove(candidate.schedulers, index)
  end, selectedAfterDelete)
end

-- Assign one Scheduler Definition to a stable slot, or clear the slot when definitionId is empty.
function FugSchedulerRuntime.assignSlot(slotNumber, definitionId)
  return FugSchedulerRuntime.commitScheduleEdit("Scheduler Slot " .. slotNumber .. " assignment updated", function(candidate)
    local slot = candidate.schedulerSlots[slotNumber]
    if not slot then return false, "Scheduler Slot no longer exists" end
    definitionId = definitionId ~= "" and definitionId or nil
    if definitionId then
      if not FugSchedulerRuntime.itemById(candidate.schedulers, definitionId) then
        return false, "selected Scheduler Definition no longer exists"
      end
      for otherSlotNumber, otherSlot in ipairs(candidate.schedulerSlots) do
        if otherSlotNumber ~= slotNumber and otherSlot.schedulerId == definitionId then
          return false, "Scheduler Definition is already assigned to Slot " .. otherSlotNumber
        end
      end
    end
    slot.schedulerId = definitionId
    slot.enabled = false
    slot.paused = false
    slot.pauseMode = slot.pauseMode or "Manual"
    slot.pauseDurationMinutes = slot.pauseDurationMinutes or 60
    slot.pauseUntilTime = slot.pauseUntilTime or ""
    slot.pauseIntent = nil
    slot.advancedOccurrence = nil
  end, FugSchedulerRuntime.selectedSchedulerId, "SchedulerDefinitionEditorStatus")
end

-- Unassign the selected Scheduler Definition from its current slot.
function FugSchedulerRuntime.unassignSelectedDefinition()
  local scheduler = FugSchedulerRuntime.selectedScheduler()
  local slotNumber = scheduler and FugSchedulerRuntime.activeSchedule._assignedSlotBySchedulerId[scheduler.id] or nil
  if not slotNumber then
    FugSchedulerRuntime.refreshSchedulerEditor("Selected Scheduler Definition is already unassigned")
    return false
  end
  return FugSchedulerRuntime.assignSlot(slotNumber, nil)
end

-- Persist the current validated model without changing its revision or rebuilding runtime plans.
function FugSchedulerRuntime.persistActiveScheduleSnapshot()
  if not FugSchedulerRuntime.activeSchedule or not Controls.ScheduleData then return false end
  local persisted = FugSchedulerRuntime.copyPersisted(FugSchedulerRuntime.activeSchedule)
  FugSchedulerRuntime.normalizeScheduleArrays(persisted)
  local serialized = FugSchedulerRuntime.encodeJson(persisted)
  if serialized == "" then return false end
  FugSchedulerRuntime.writingScheduleData = true
  local writeOk = pcall(function() Controls.ScheduleData.String = serialized end)
  FugSchedulerRuntime.writingScheduleData = false
  return writeOk
end

-- Persist one known-safe Slot operational mutation without rebuilding its compiled execution plan.
function FugSchedulerRuntime.updateSlotOperationalState(slotNumber, description, mutate, deferRefresh)
  local schedule = FugSchedulerRuntime.activeSchedule
  local slot = schedule and schedule.schedulerSlots[slotNumber] or nil
  local scheduler = slot and slot.schedulerId and schedule._schedulersById[slot.schedulerId] or nil
  if not slot or not scheduler then
    FugSchedulerRuntime.logLine(description .. " rejected: Scheduler Slot is unassigned", LogLevel.ERROR)
    FugSchedulerRuntime.refreshSlotControls()
    FugSchedulerRuntime.refreshInspector()
    return false
  end

  local previousSlot = FugSchedulerRuntime.copyPersisted(slot)
  local previousRevision = schedule.revision
  local mutateOk, mutateResult, mutateError = pcall(mutate, slot, scheduler)
  if not mutateOk or mutateResult == false then
    local message = description .. " rejected: " .. tostring(mutateOk and mutateError or mutateResult)
    FugSchedulerRuntime.logLine(message, LogLevel.ERROR)
    FugSchedulerRuntime.refreshSlotControls()
    FugSchedulerRuntime.refreshInspector()
    return false
  end

  schedule.revision = (tonumber(schedule.revision) or 0) + 1
  scheduler._enabled = slot.enabled == true
  scheduler._paused = slot.paused == true
  scheduler._pauseSlot = slot
  local persisted = FugSchedulerRuntime.copyPersisted(schedule)
  FugSchedulerRuntime.normalizeScheduleArrays(persisted)
  local serialized = FugSchedulerRuntime.encodeJson(persisted)
  if serialized == "" then
    schedule.schedulerSlots[slotNumber] = previousSlot
    schedule._slotsByNumber[slotNumber] = previousSlot
    schedule.revision = previousRevision
    scheduler._enabled = previousSlot.enabled == true
    scheduler._paused = previousSlot.paused == true
    scheduler._pauseSlot = previousSlot
    return false
  end

  FugSchedulerRuntime.writingScheduleData = true
  local writeOk, writeError = pcall(function() Controls.ScheduleData.String = serialized end)
  FugSchedulerRuntime.writingScheduleData = false
  if not writeOk then
    schedule.schedulerSlots[slotNumber] = previousSlot
    schedule._slotsByNumber[slotNumber] = previousSlot
    schedule.revision = previousRevision
    scheduler._enabled = previousSlot.enabled == true
    scheduler._paused = previousSlot.paused == true
    scheduler._pauseSlot = previousSlot
    FugSchedulerRuntime.logLine(description .. " rejected: " .. tostring(writeError), LogLevel.ERROR)
    return false
  end
  local plan = FugSchedulerRuntime.runtimePlans[scheduler.id]
  if plan then
    plan.scheduler = scheduler
    plan.configurationRevision = schedule.revision
  end

  local function refreshOperationalViews()
    FugSchedulerRuntime.refreshSlotControls()
    FugSchedulerRuntime.refreshInspector()
    FugSchedulerRuntime.refreshStatus()
    if Controls.TestDateTime and (Controls.TestDateTime.String or "") ~= "" then
      FugSchedulerRuntime.resolveSelectedTime()
    else
      FugSchedulerRuntime.publishLiveRuntimeStatus()
    end
  end
  if deferRefresh then Timer.CallAfter(refreshOperationalViews, 0.02) else refreshOperationalViews() end
  FugSchedulerRuntime.logLine(description .. " committed at revision " .. schedule.revision, LogLevel.INFO, {
    schedulerLabel = scheduler.label,
    schedulerId = scheduler.id,
    reason = "slot transport"
  })
  return true
end

-- Clear the developer-only deterministic preview before entering normal live operation.
function FugSchedulerRuntime.clearDiagnosticTestTime(reason, shouldLog)
  if not Controls.TestDateTime or (Controls.TestDateTime.String or "") == "" then return false end
  Controls.TestDateTime.String = ""
  if shouldLog then
    FugSchedulerRuntime.logLine("Diagnostic Test Date/Time cleared: " .. tostring(reason), LogLevel.INFO)
  end
  return true
end

-- Change one assigned Slot's immediate enabled state while preserving its execution cursor.
function FugSchedulerRuntime.setSlotState(slotNumber, field, value)
  if field == "paused" then return FugSchedulerRuntime.setSlotPaused(slotNumber, value) end
  if field == "enabled" and value == true then
    FugSchedulerRuntime.clearDiagnosticTestTime("Scheduler Slot " .. slotNumber .. " enabled", true)
  end
  return FugSchedulerRuntime.updateSlotOperationalState(slotNumber,
    "Scheduler Slot " .. slotNumber .. " " .. field .. " state updated",
    function(slot) slot[field] = value == true end)
end

-- Change one Slot's saved pause mode or configuration and re-arm an active pause immediately.
function FugSchedulerRuntime.setSlotPauseConfiguration(slotNumber, field, value)
  local slot, scheduler = FugSchedulerRuntime.slotAssignment(slotNumber)
  if not slot or not scheduler then return false end
  local candidate = FugSchedulerRuntime.copyPersisted(slot)
  if field == "pauseMode" then
    if not PauseModes[value] then
      FugSchedulerRuntime.refreshSlotControls()
      FugSchedulerRuntime.refreshInspector()
      FugSchedulerRuntime.setText("InspectorPauseStatus", "Pause edit rejected: invalid pause mode")
      return false
    end
    candidate.pauseMode = value
  elseif field == "pauseDurationMinutes" then
    local minutes = tonumber(value)
    if not minutes or minutes < 1 or minutes > 525600 or minutes % 1 ~= 0 then
      FugSchedulerRuntime.refreshSlotControls()
      FugSchedulerRuntime.refreshInspector()
      FugSchedulerRuntime.setText("InspectorPauseStatus", "Pause edit rejected: duration must be 1-525600 whole minutes")
      return false
    end
    candidate.pauseDurationMinutes = minutes
  elseif field == "pauseUntilTime" then
    candidate.pauseUntilTime = tostring(value or "")
  else
    return false
  end

  local rearmedIntent
  if slot.paused then
    local intent, intentError = FugSchedulerRuntime.buildPauseIntent(candidate, scheduler, os.time())
    if not intent then
      FugSchedulerRuntime.refreshSlotControls()
      FugSchedulerRuntime.refreshInspector()
      FugSchedulerRuntime.setText("InspectorPauseStatus", "Pause edit rejected: " .. tostring(intentError))
      return false
    end
    rearmedIntent = intent
  end
  return FugSchedulerRuntime.updateSlotOperationalState(slotNumber,
    "Scheduler Slot " .. slotNumber .. " pause configuration updated",
    function(activeSlot)
      activeSlot.pauseMode = candidate.pauseMode
      activeSlot.pauseDurationMinutes = candidate.pauseDurationMinutes
      activeSlot.pauseUntilTime = candidate.pauseUntilTime
      if activeSlot.paused then activeSlot.pauseIntent = rearmedIntent end
    end)
end

-- Activate or clear the configured pause intent for one assigned Slot.
function FugSchedulerRuntime.setSlotPaused(slotNumber, paused, reason, deferRefresh)
  local slot, scheduler = FugSchedulerRuntime.slotAssignment(slotNumber)
  if not slot or not scheduler then return false end
  local intent
  if paused then
    local intentError
    intent, intentError = FugSchedulerRuntime.buildPauseIntent(slot, scheduler, os.time())
    if not intent then
      FugSchedulerRuntime.refreshSlotControls()
      FugSchedulerRuntime.refreshInspector()
      FugSchedulerRuntime.setText("InspectorPauseStatus", "Pause rejected: " .. tostring(intentError))
      return false
    end
  end
  local description = reason or (paused and "pause activated" or "pause cleared")
  return FugSchedulerRuntime.updateSlotOperationalState(slotNumber,
    "Scheduler Slot " .. slotNumber .. " " .. description,
    function(activeSlot)
      activeSlot.paused = paused == true
      activeSlot.pauseIntent = paused and intent or nil
    end,
    deferRefresh)
end

-- Return whether the plugin-wide automatic execution safety control is armed.
function FugSchedulerRuntime.automaticExecutionEnabled()
  return Controls.AutomaticExecutionEnabled and Controls.AutomaticExecutionEnabled.Boolean == true or false
end

-- Encode one identity field with printable ASCII so persisted receipt keys remain valid JSON on every Core.
function FugSchedulerRuntime.stableIdentityPart(value)
  return (tostring(value):gsub("[^%w%-_%.~]", function(character)
    return string.format("%%%02X", string.byte(character))
  end))
end

-- Build a stable runtime-only identity for one dated, ordered Event occurrence.
function FugSchedulerRuntime.occurrenceKey(item)
  if not item then return nil end
  return table.concat({
    FugSchedulerRuntime.stableIdentityPart(item.timestamp),
    FugSchedulerRuntime.stableIdentityPart(item.date),
    FugSchedulerRuntime.stableIdentityPart(item.dayPatternId or (item.dayPattern and item.dayPattern.id)),
    FugSchedulerRuntime.stableIdentityPart(item.eventId or (item.event and item.event.id)),
    FugSchedulerRuntime.stableIdentityPart(item.sequence)
  }, "|")
end

-- Return a new schema-valid persistent one-shot execution ledger.
function FugSchedulerRuntime.emptyOneShotLedger()
  local ledger = {schemaVersion = 1, receipts = {}}
  FugSchedulerRuntime.markJsonArray(ledger.receipts)
  return ledger
end

-- Build one stable receipt identity for a dated one-shot Event Action assignment.
function FugSchedulerRuntime.oneShotReceiptKey(scheduler, occurrence, eventAction, actionIndex)
  return table.concat({
    FugSchedulerRuntime.stableIdentityPart(scheduler and scheduler.id),
    FugSchedulerRuntime.stableIdentityPart(occurrence and occurrence.timestamp),
    FugSchedulerRuntime.stableIdentityPart(occurrence and occurrence.date),
    FugSchedulerRuntime.stableIdentityPart(occurrence and
      (occurrence.dayPatternId or (occurrence.dayPattern and occurrence.dayPattern.id))),
    FugSchedulerRuntime.stableIdentityPart(occurrence and
      (occurrence.eventId or (occurrence.event and occurrence.event.id))),
    FugSchedulerRuntime.stableIdentityPart(occurrence and occurrence.sequence),
    FugSchedulerRuntime.stableIdentityPart(actionIndex),
    FugSchedulerRuntime.stableIdentityPart(eventAction and eventAction.actionId)
  }, "|")
end

-- Convert legacy control-character receipt separators into the printable current key format.
function FugSchedulerRuntime.normaliseOneShotReceiptKey(key)
  if type(key) ~= "string" or not key:find("[\30\31]") then return key end
  local parts = {}
  for part in key:gmatch("[^\30\31]+") do
    table.insert(parts, FugSchedulerRuntime.stableIdentityPart(part))
  end
  return table.concat(parts, "|")
end

-- Validate one persisted ledger and return a clean copy without installing it.
function FugSchedulerRuntime.validateOneShotLedger(candidate)
  if type(candidate) ~= "table" or tonumber(candidate.schemaVersion) ~= 1 or
      type(candidate.receipts) ~= "table" then
    return nil, "expected one-shot ledger schema version 1"
  end
  local validated = {schemaVersion = 1, receipts = {}}
  local seen = {}
  for index, receipt in ipairs(candidate.receipts) do
    if type(receipt) ~= "table" or type(receipt.key) ~= "string" or receipt.key == "" or
        type(receipt.executedAt) ~= "number" or type(receipt.occurrenceTimestamp) ~= "number" then
      return nil, "invalid one-shot receipt at index " .. tostring(index)
    end
    local normalisedKey = FugSchedulerRuntime.normaliseOneShotReceiptKey(receipt.key)
    if not seen[normalisedKey] then
      seen[normalisedKey] = true
      table.insert(validated.receipts, {
        key = normalisedKey,
        executedAt = math.floor(receipt.executedAt),
        occurrenceTimestamp = math.floor(receipt.occurrenceTimestamp)
      })
    end
  end
  FugSchedulerRuntime.markJsonArray(validated.receipts)
  return validated, nil
end

-- Bound ledger age and count in one linear pass while retaining future-dated receipts after clock movement.
function FugSchedulerRuntime.pruneOneShotLedger(ledger, now)
  local cutoff = now - FugSchedulerRuntime.oneShotLedgerRetentionSeconds
  local retained = {}
  for _, receipt in ipairs(ledger.receipts or {}) do
    if receipt.executedAt >= cutoff then table.insert(retained, receipt) end
  end
  if #retained > FugSchedulerRuntime.oneShotLedgerMaximumReceipts then
    local bounded = {}
    local first = #retained - FugSchedulerRuntime.oneShotLedgerMaximumReceipts + 1
    for index = first, #retained do table.insert(bounded, retained[index]) end
    retained = bounded
  end
  ledger.receipts = retained
  FugSchedulerRuntime.markJsonArray(ledger.receipts)
  return ledger
end

-- Install one validated ledger in its persistent control and rebuild its runtime lookup index.
function FugSchedulerRuntime.persistOneShotLedger(candidate)
  local validated, validationError = FugSchedulerRuntime.validateOneShotLedger(candidate)
  if not validated then return false, validationError end
  local encodeOk, serialized = pcall(FugSchedulerRuntime.json.encode, validated)
  if not encodeOk or not serialized or serialized == "" then
    return false, "ledger JSON serialization failed"
  end
  if serialized:find("[\30\31]") then
    return false, "ledger JSON serialization contained unsafe control characters"
  end
  if not Controls.OneShotExecutionLedger then return false, "one-shot ledger control is unavailable" end

  FugSchedulerRuntime.writingOneShotLedger = true
  local writeOk, writeError = pcall(function() Controls.OneShotExecutionLedger.String = serialized end)
  FugSchedulerRuntime.writingOneShotLedger = false
  if not writeOk then return false, tostring(writeError) end

  FugSchedulerRuntime.oneShotLedger = validated
  FugSchedulerRuntime.oneShotReceiptIndex = {}
  for _, receipt in ipairs(validated.receipts) do
    FugSchedulerRuntime.oneShotReceiptIndex[receipt.key] = receipt
  end
  return true, nil
end

-- Load the persistent one-shot ledger without allowing malformed data to replace valid runtime state.
function FugSchedulerRuntime.reloadOneShotLedger()
  local source = Controls.OneShotExecutionLedger and Controls.OneShotExecutionLedger.String or ""
  local legacySeparators = source:find("[\30\31]") ~= nil
  local candidate
  if source == "" then
    candidate = FugSchedulerRuntime.emptyOneShotLedger()
  else
    -- Build 0.1.0.43 and earlier could persist raw ASCII 30/31 separators on physical Cores.
    -- Escape those bytes before decoding; validation then migrates every legacy key to printable form.
    local decodableSource = source:gsub("\30", "\\u001E"):gsub("\31", "\\u001F")
    local decodeOk, decoded = pcall(FugSchedulerRuntime.json.decode, decodableSource)
    if not decodeOk then
      FugSchedulerRuntime.logLine("One-shot ledger JSON is invalid; previous ledger retained", LogLevel.ERROR)
      return false
    end
    candidate = decoded
  end
  local validated, validationError = FugSchedulerRuntime.validateOneShotLedger(candidate)
  if not validated then
    FugSchedulerRuntime.logLine("One-shot ledger rejected: " .. tostring(validationError), LogLevel.ERROR)
    return false
  end
  FugSchedulerRuntime.pruneOneShotLedger(validated, FugSchedulerRuntime.executionNow())
  local persisted, persistError = FugSchedulerRuntime.persistOneShotLedger(validated)
  if not persisted then
    FugSchedulerRuntime.logLine("One-shot ledger could not be loaded: " .. tostring(persistError), LogLevel.ERROR)
    return false
  end
  if legacySeparators then
    FugSchedulerRuntime.logLine("Legacy one-shot ledger receipt keys migrated to JSON-safe format", LogLevel.INFO)
  end
  return true
end

-- Atomically claim unrecorded one-shot assignments before any callback is invoked.
function FugSchedulerRuntime.claimOneShotActions(scheduler, occurrence, actionIndexes, now)
  local claimed = {}
  if #actionIndexes == 0 then return claimed, true end
  if not FugSchedulerRuntime.oneShotLedger then return claimed, false, "one-shot ledger is unavailable" end

  local missing = {}
  for _, actionIndex in ipairs(actionIndexes) do
    local eventAction = occurrence.event.actions[actionIndex]
    local key = FugSchedulerRuntime.oneShotReceiptKey(scheduler, occurrence, eventAction, actionIndex)
    local receipt = FugSchedulerRuntime.oneShotReceiptIndex[key]
    if not receipt or receipt.executedAt < now - FugSchedulerRuntime.oneShotLedgerRetentionSeconds then
      table.insert(missing, {actionIndex = actionIndex, key = key})
    end
  end
  if #missing == 0 then return claimed, true end

  local candidate = FugSchedulerRuntime.copyPersisted(FugSchedulerRuntime.oneShotLedger)
  FugSchedulerRuntime.pruneOneShotLedger(candidate, now)
  local existing = {}
  for _, receipt in ipairs(candidate.receipts or {}) do existing[receipt.key] = true end

  for _, item in ipairs(missing) do
    if not existing[item.key] then
      existing[item.key] = true
      claimed[item.actionIndex] = true
      table.insert(candidate.receipts, {
        key = item.key,
        executedAt = now,
        occurrenceTimestamp = occurrence.timestamp
      })
    end
  end
  if next(claimed) == nil then return claimed, true end

  FugSchedulerRuntime.pruneOneShotLedger(candidate, now)
  local retained = {}
  for _, receipt in ipairs(candidate.receipts or {}) do retained[receipt.key] = true end
  for actionIndex in pairs(claimed) do
    local eventAction = occurrence.event.actions[actionIndex]
    local key = FugSchedulerRuntime.oneShotReceiptKey(scheduler, occurrence, eventAction, actionIndex)
    if not retained[key] then
      return {}, false, "one-shot ledger capacity could not retain the new receipt"
    end
  end
  local persisted, persistError = FugSchedulerRuntime.persistOneShotLedger(candidate)
  if not persisted then return {}, false, persistError end
  return claimed, true
end

-- Copy the stable identity needed to retain a manually advanced occurrence across runtime restarts.
function FugSchedulerRuntime.occurrenceSnapshot(item, advancedAt)
  if not item then return nil end
  return {
    timestamp = item.timestamp,
    date = item.date,
    dayPatternId = item.dayPatternId or (item.dayPattern and item.dayPattern.id),
    eventId = item.eventId or (item.event and item.event.id),
    sequence = item.sequence,
    advancedAt = advancedAt or os.time()
  }
end

-- Clear a consumed or invalid persisted advance marker outside the active timer callback.
function FugSchedulerRuntime.queueClearAdvancedOccurrence(plan, reason)
  if not plan or plan.advanceClearPending then return end
  local slot = plan.scheduler and plan.scheduler._pauseSlot or nil
  if not slot or not slot.advancedOccurrence then return end
  plan.advanceClearPending = true
  Timer.CallAfter(function()
    local currentPlan = FugSchedulerRuntime.runtimePlans[plan.schedulerId]
    if currentPlan then currentPlan.advanceClearPending = false end
    local activeSlot = FugSchedulerRuntime.activeSchedule and
      FugSchedulerRuntime.activeSchedule.schedulerSlots[plan.slotNumber] or nil
    if not activeSlot or not activeSlot.advancedOccurrence then return end
    FugSchedulerRuntime.updateSlotOperationalState(
      plan.slotNumber,
      "Scheduler Slot " .. plan.slotNumber .. " manual advance marker cleared",
      function(persistedSlot) persistedSlot.advancedOccurrence = nil end,
      true
    )
    FugSchedulerRuntime.logLine("Manual advance marker cleared: " .. tostring(reason), LogLevel.DEBUG, {
      schedulerLabel = plan.scheduler.label,
      schedulerId = plan.scheduler.id,
      reason = "manual advance"
    })
  end, 0.02)
end

-- Reapply a future manually advanced occurrence after plan creation or runtime restart.
function FugSchedulerRuntime.applyPersistedAdvance(plan, now)
  local slot = plan and plan.scheduler and plan.scheduler._pauseSlot or nil
  local snapshot = slot and slot.advancedOccurrence or nil
  if not snapshot then return false end
  if tonumber(snapshot.timestamp) <= now then
    FugSchedulerRuntime.queueClearAdvancedOccurrence(plan, "scheduled time reached")
    return false
  end
  local targetKey = FugSchedulerRuntime.occurrenceKey(snapshot)
  local targetIndex
  for index, occurrence in ipairs(plan.occurrences or {}) do
    if FugSchedulerRuntime.occurrenceKey(occurrence) == targetKey then targetIndex = index break end
  end
  if not targetIndex then
    FugSchedulerRuntime.queueClearAdvancedOccurrence(plan, "target no longer exists")
    return false
  end
  plan.currentIndex = targetIndex
  FugSchedulerRuntime.refreshPlanCursor(plan)
  plan.lastTransitionReason = "Manual advance restored"
  return true
end

-- Return one Scheduler's compiled runtime plan.
function FugSchedulerRuntime.executionState(schedulerId)
  return FugSchedulerRuntime.runtimePlans[schedulerId]
end

-- Publish the latest execution result and route it through the centralized logger.
function FugSchedulerRuntime.setExecutionMessage(message, messageLevel, context, logText)
  FugSchedulerRuntime.lastExecutionMessage = tostring(message)
  FugSchedulerRuntime.setText("ExecutionStatus", FugSchedulerRuntime.lastExecutionMessage)
  FugSchedulerRuntime.logLine(logText or FugSchedulerRuntime.lastExecutionMessage, messageLevel or LogLevel.INFO, context)
end

-- Stop repeat scheduling for one Scheduler without affecting timeline resolution.
function FugSchedulerRuntime.clearRepeats(state)
  state.repeatDeadlines = {}
end

-- Invoke one registered Event Action with callback isolation and execution diagnostics.
function FugSchedulerRuntime.executeEventAction(scheduler, occurrence, eventAction, actionIndex, reason)
  if eventAction.enabled == false then return false end
  local action = FugSchedulerRuntime.actionsById[eventAction.actionId]
  local event = occurrence and occurrence.event or nil
  local occurrenceLabel = event and event.label or "Unknown Event"
  local context = {
    schedulerLabel = scheduler.label,
    schedulerId = scheduler.id,
    eventLabel = occurrenceLabel,
    eventId = event and event.id or nil,
    actionLabel = action and action.label or nil,
    actionId = eventAction.actionId,
    actionIndex = actionIndex,
    reason = reason
  }
  if not action then
    local message = string.format(
      "Execution skipped: Scheduler %s Event %s Action %s is unavailable",
      scheduler.label,
      occurrenceLabel,
      tostring(eventAction.actionId)
    )
    local state = FugSchedulerRuntime.executionState(scheduler.id)
    if state then state.lastCallbackResult = message end
    FugSchedulerRuntime.setExecutionMessage(message, LogLevel.ERROR, context, "Action is unavailable; execution skipped")
    return false
  end

  local callbackOk, callbackError = pcall(action.callback)
  local state = FugSchedulerRuntime.executionState(scheduler.id)
  if callbackOk then
    local message = string.format(
      "Executed %s / %s / %s (%s, Action %d)",
      scheduler.label,
      occurrenceLabel,
      action.label,
      reason,
      actionIndex
    )
    if state then state.lastCallbackResult = message end
    local level = reason == "repeat" and LogLevel.DEBUG or LogLevel.INFO
    FugSchedulerRuntime.setExecutionMessage(message, level, context, "Executed successfully")
    return true
  end

  local message = string.format(
    "Callback error: %s / %s / %s: %s",
    scheduler.label,
    occurrenceLabel,
    action.id,
    tostring(callbackError)
  )
  if state then state.lastCallbackResult = message end
  FugSchedulerRuntime.setExecutionMessage(
    message,
    LogLevel.ERROR,
    context,
    "Callback failed: " .. tostring(callbackError)
  )
  return false
end

-- Start repeat deadlines for the current occurrence without producing catch-up bursts.
function FugSchedulerRuntime.scheduleRepeats(state, occurrence, now)
  FugSchedulerRuntime.clearRepeats(state)
  if not occurrence then return end
  for actionIndex, eventAction in ipairs(occurrence.event.actions or {}) do
    if eventAction.enabled ~= false and not eventAction.oneShot and eventAction.repeatSeconds then
      state.repeatDeadlines[actionIndex] = {
        due = now + eventAction.repeatSeconds,
        actionId = eventAction.actionId,
        repeatSeconds = eventAction.repeatSeconds
      }
    end
  end
end

-- Claim every enabled one-shot assignment in an occurrence before callback execution begins.
function FugSchedulerRuntime.claimOccurrenceOneShots(scheduler, occurrence, now)
  local indexes = {}
  for actionIndex, eventAction in ipairs(occurrence.event.actions or {}) do
    if eventAction.enabled ~= false and eventAction.oneShot then table.insert(indexes, actionIndex) end
  end
  local claimed, claimOk, claimError = FugSchedulerRuntime.claimOneShotActions(
    scheduler, occurrence, indexes, now)
  if not claimOk then
    FugSchedulerRuntime.setExecutionMessage(
      "One-shot execution blocked because its receipt could not be persisted: " .. tostring(claimError),
      LogLevel.ERROR,
      {schedulerLabel = scheduler.label, schedulerId = scheduler.id, reason = "one-shot ledger"}
    )
  end
  return claimed, claimOk
end

-- Execute every enabled Event Action at a normally observed Event edge.
function FugSchedulerRuntime.executeOccurrence(scheduler, state, occurrence, reason, now)
  state.activeOccurrence = occurrence
  state.activeOccurrenceKey = FugSchedulerRuntime.occurrenceKey(occurrence)
  state.lastTransitionReason = reason
  FugSchedulerRuntime.clearRepeats(state)

  local claimedOneShots = FugSchedulerRuntime.claimOccurrenceOneShots(scheduler, occurrence, now)
  for actionIndex, eventAction in ipairs(occurrence.event.actions or {}) do
    if eventAction.enabled ~= false and (not eventAction.oneShot or claimedOneShots[actionIndex]) then
      FugSchedulerRuntime.executeEventAction(scheduler, occurrence, eventAction, actionIndex, reason)
    end
  end
  FugSchedulerRuntime.scheduleRepeats(state, occurrence, now)
end

-- Recover only the latest occurrence's unrecorded one-shots when it falls inside the global tolerance.
function FugSchedulerRuntime.recoverCurrentOneShots(scheduler, state, occurrence, reason, now, afterTimestamp)
  local tolerance = FugSchedulerRuntime.oneShotToleranceSeconds()
  if tolerance <= 0 or not occurrence then return false end
  if afterTimestamp and occurrence.timestamp <= afterTimestamp then return false end
  local lateness = now - occurrence.timestamp
  if lateness < 0 or lateness > tolerance then return false end

  local claimedOneShots = FugSchedulerRuntime.claimOccurrenceOneShots(scheduler, occurrence, now)
  local executed = false
  for actionIndex, eventAction in ipairs(occurrence.event.actions or {}) do
    if eventAction.enabled ~= false and eventAction.oneShot and claimedOneShots[actionIndex] then
      FugSchedulerRuntime.executeEventAction(scheduler, occurrence, eventAction, actionIndex, reason)
      executed = true
    end
  end
  if executed then
    state.lastTransitionReason = reason
    FugSchedulerRuntime.logLine(
      string.format("Recovered latest one-shot Event %d seconds late", lateness),
      LogLevel.INFO,
      {schedulerLabel = scheduler.label, schedulerId = scheduler.id,
       eventLabel = occurrence.event.label, eventId = occurrence.event.id, reason = reason}
    )
  end
  return executed
end

-- Activate the already-current Event after lifecycle or configuration transitions.
-- When optionName is nil, every enabled stateful Action reconciles immediately.
function FugSchedulerRuntime.restoreCurrentOccurrence(scheduler, state, occurrence, optionName, reason, now)
  state.activeOccurrence = occurrence
  state.activeOccurrenceKey = FugSchedulerRuntime.occurrenceKey(occurrence)
  state.lastTransitionReason = reason
  FugSchedulerRuntime.clearRepeats(state)
  if not occurrence then return end

  for actionIndex, eventAction in ipairs(occurrence.event.actions or {}) do
    if eventAction.enabled ~= false and not eventAction.oneShot and
        (optionName == nil or eventAction[optionName] == true) then
      FugSchedulerRuntime.executeEventAction(scheduler, occurrence, eventAction, actionIndex, reason)
    end
  end
  FugSchedulerRuntime.scheduleRepeats(state, occurrence, now)
end

-- Execute the selected Slot's next occurrence immediately and suppress its later scheduled edge.
function FugSchedulerRuntime.advanceSlotToNextEvent(slotNumber)
  local slot, scheduler = FugSchedulerRuntime.slotAssignment(slotNumber)
  if not slot or not scheduler then
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "Advance rejected: Scheduler Slot is unassigned")
    return false
  end
  if not FugSchedulerRuntime.automaticExecutionEnabled() then
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "Advance rejected: Master Enable is off")
    return false
  end
  if not slot.enabled then
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "Advance rejected: Scheduler Slot is disabled")
    return false
  end

  FugSchedulerRuntime.clearDiagnosticTestTime("manual Advance to Next Event", true)
  local plan = FugSchedulerRuntime.runtimePlans[scheduler.id]
  if not plan then
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "Advance rejected: runtime plan is unavailable")
    return false
  end
  local now = FugSchedulerRuntime.executionNow()
  if not plan.initialized then
    FugSchedulerRuntime.positionPlanCursor(plan, now)
    plan.initialized = true
    plan.lastObservedTimestamp = now
  end
  if not plan.nextOccurrence then FugSchedulerRuntime.extendPlanForward(plan) end
  local target = plan.nextOccurrence
  local targetIndex = plan.nextIndex
  if not target or not targetIndex then
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "Advance rejected: no next Event is available")
    return false
  end

  local snapshot = FugSchedulerRuntime.occurrenceSnapshot(target, now)
  local persisted = FugSchedulerRuntime.updateSlotOperationalState(
    slotNumber,
    "Scheduler Slot " .. slotNumber .. " advanced to next Event",
    function(activeSlot)
      activeSlot.paused = false
      activeSlot.pauseIntent = nil
      activeSlot.advancedOccurrence = snapshot
    end,
    true
  )
  if not persisted then
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "Advance rejected: transport state could not be persisted")
    return false
  end

  plan.currentIndex = targetIndex
  FugSchedulerRuntime.refreshPlanCursor(plan)
  FugSchedulerRuntime.executeOccurrence(scheduler, plan, target, "manual advance", now)
  plan.lastObservedTimestamp = now
  plan.lastEnabled = true
  plan.lastPaused = false
  plan.lastAutomaticEnabled = true
  local message = "Advanced to " .. FugSchedulerRuntime.formatEvent(target) .. "; active pause cleared"
  FugSchedulerRuntime.setText("InspectorAdvanceStatus", message)
  FugSchedulerRuntime.publishLiveRuntimeStatus()
  return true
end

-- Clear a manual advance and re-anchor the Slot to the Event that is current at wall-clock time.
function FugSchedulerRuntime.restoreSlotScheduleState(slotNumber)
  local slot, scheduler = FugSchedulerRuntime.slotAssignment(slotNumber)
  if not slot or not scheduler then
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "Restore rejected: Scheduler Slot is unassigned")
    return false
  end
  if not slot.advancedOccurrence then
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "No manual advance is active; schedule state is already current")
    return true
  end

  local plan = FugSchedulerRuntime.runtimePlans[scheduler.id]
  if not plan then
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "Restore rejected: runtime plan is unavailable")
    return false
  end

  FugSchedulerRuntime.clearDiagnosticTestTime("Restore Schedule State", true)
  local persisted = FugSchedulerRuntime.updateSlotOperationalState(
    slotNumber,
    "Scheduler Slot " .. slotNumber .. " schedule state restored",
    function(activeSlot) activeSlot.advancedOccurrence = nil end,
    true
  )
  if not persisted then
    FugSchedulerRuntime.setText("InspectorAdvanceStatus", "Restore rejected: transport state could not be persisted")
    return false
  end

  local now = FugSchedulerRuntime.executionNow()
  FugSchedulerRuntime.positionPlanCursor(plan, now)
  plan.initialized = true
  plan.lastObservedTimestamp = now
  local allowed = FugSchedulerRuntime.automaticExecutionEnabled() and slot.enabled == true and slot.paused ~= true
  if allowed then
    FugSchedulerRuntime.restoreCurrentOccurrence(
      scheduler, plan, plan.currentOccurrence, "fireOnStartup", "schedule state restore", now)
  else
    plan.activeOccurrence = plan.currentOccurrence
    plan.activeOccurrenceKey = FugSchedulerRuntime.occurrenceKey(plan.currentOccurrence)
    plan.lastTransitionReason = "Schedule state restored while execution blocked"
    FugSchedulerRuntime.clearRepeats(plan)
  end
  plan.lastEnabled = slot.enabled == true
  plan.lastPaused = slot.paused == true
  plan.lastAutomaticEnabled = FugSchedulerRuntime.automaticExecutionEnabled()

  local message = "Restored schedule state to " .. FugSchedulerRuntime.formatEvent(plan.currentOccurrence)
  FugSchedulerRuntime.setExecutionMessage(message, LogLevel.INFO, {
    schedulerLabel = scheduler.label,
    schedulerId = scheduler.id,
    reason = "schedule state restore"
  })
  FugSchedulerRuntime.setText("InspectorAdvanceStatus", message)
  FugSchedulerRuntime.publishLiveRuntimeStatus()
  return true
end

-- Run due repeats once and reschedule from now so delayed polls never create callback bursts.
function FugSchedulerRuntime.processRepeats(scheduler, state, currentOccurrence, now)
  if not currentOccurrence or state.activeOccurrenceKey ~= FugSchedulerRuntime.occurrenceKey(currentOccurrence) then return end

  for actionIndex, eventAction in ipairs(currentOccurrence.event.actions or {}) do
    local repeatState = state.repeatDeadlines[actionIndex]
    local shouldRepeat = eventAction.enabled ~= false and not eventAction.oneShot and eventAction.repeatSeconds ~= nil
    local repeatMatches = repeatState and repeatState.actionId == eventAction.actionId and
      repeatState.repeatSeconds == eventAction.repeatSeconds
    if shouldRepeat and not repeatMatches then
      state.repeatDeadlines[actionIndex] = {
        due = now + eventAction.repeatSeconds,
        actionId = eventAction.actionId,
        repeatSeconds = eventAction.repeatSeconds
      }
    elseif not shouldRepeat then
      state.repeatDeadlines[actionIndex] = nil
    end
  end

  for actionIndex, repeatState in pairs(state.repeatDeadlines or {}) do
    local eventAction = currentOccurrence.event.actions[actionIndex]
    local assignmentStillMatches = eventAction and eventAction.enabled ~= false and not eventAction.oneShot and
      eventAction.actionId == repeatState.actionId and eventAction.repeatSeconds == repeatState.repeatSeconds
    if not assignmentStillMatches then
      state.repeatDeadlines[actionIndex] = nil
    elseif repeatState.due <= now then
      FugSchedulerRuntime.executeEventAction(scheduler, currentOccurrence, eventAction, actionIndex, "repeat")
      repeatState.due = now + eventAction.repeatSeconds
    end
  end
end

-- Return how an active automatic pause expires during this poll, if at all.
function FugSchedulerRuntime.pauseExpiryForPoll(plan, crossed, now)
  local slot = plan.scheduler and plan.scheduler._pauseSlot or nil
  local intent = slot and slot.paused and slot.pauseIntent or nil
  if not intent or intent.mode == "Manual" then return nil end
  if intent.mode == "Duration" or intent.mode == "UntilTime" then
    local expiresAt = tonumber(intent.expiresAt)
    if not expiresAt or now < expiresAt then return nil end
    local resumeIndex
    for index, occurrence in ipairs(crossed or {}) do
      if occurrence.timestamp >= expiresAt then resumeIndex = index break end
    end
    return {reason = "automatic timed pause expired", resumeIndex = resumeIndex}
  end
  local target = intent.target
  if not target or not tonumber(target.timestamp) then return nil end
  local targetKey = FugSchedulerRuntime.occurrenceKey(target)
  for index, occurrence in ipairs(crossed or {}) do
    if FugSchedulerRuntime.occurrenceKey(occurrence) == targetKey then
      return {reason = "automatic " .. PauseModes[intent.mode].label .. " pause expired", resumeIndex = index}
    end
  end
  if now >= target.timestamp then
    return {reason = "automatic pause target passed while execution was unavailable", overdue = true}
  end
  return nil
end

-- Clear an automatically expired pause immediately, then persist it outside the timer callback.
function FugSchedulerRuntime.expirePlanPause(plan, reason)
  local slot = plan.scheduler and plan.scheduler._pauseSlot or nil
  if not slot or not slot.paused then return false end
  slot.paused = false
  slot.pauseIntent = nil
  plan.scheduler._paused = false
  Timer.CallAfter(function()
    local activeSlot = FugSchedulerRuntime.activeSchedule and
      FugSchedulerRuntime.activeSchedule.schedulerSlots[plan.slotNumber] or nil
    if not activeSlot or activeSlot.paused then return end
    FugSchedulerRuntime.updateSlotOperationalState(plan.slotNumber,
      "Scheduler Slot " .. plan.slotNumber .. " " .. tostring(reason),
      function(persistedSlot)
        persistedSlot.paused = false
        persistedSlot.pauseIntent = nil
      end,
      true)
  end, 0.02)
  return true
end

-- Process one Scheduler from its cached cursor; this is the only steady-state execution path.
function FugSchedulerRuntime.processSchedulerExecution(plan)
  local scheduler = plan.scheduler
  local now = FugSchedulerRuntime.executionNow()
  local automaticEnabled = FugSchedulerRuntime.automaticExecutionEnabled()

  if not plan.initialized then
    FugSchedulerRuntime.positionPlanCursor(plan, now)
    FugSchedulerRuntime.applyPersistedAdvance(plan, now)
    plan.initialized = true
    plan.lastObservedTimestamp = now
    plan.activeOccurrence = plan.currentOccurrence
    plan.activeOccurrenceKey = FugSchedulerRuntime.occurrenceKey(plan.currentOccurrence)
    plan.lastTransitionReason = "Initialised"
    local expiry = FugSchedulerRuntime.pauseExpiryForPoll(plan, {}, now)
    if expiry then FugSchedulerRuntime.expirePlanPause(plan, expiry.reason) end
    local allowed = automaticEnabled and scheduler._enabled and not scheduler._paused
    if allowed then
      local optionName = expiry and "fireOnResume" or "fireOnStartup"
      local reason = expiry and "pause expired during startup" or "startup"
      FugSchedulerRuntime.restoreCurrentOccurrence(scheduler, plan, plan.currentOccurrence, optionName, reason, now)
      if not expiry then
        FugSchedulerRuntime.recoverCurrentOneShots(
          scheduler, plan, plan.currentOccurrence, "startup late recovery", now, nil)
      end
    end
    plan.lastEnabled = scheduler._enabled
    plan.lastPaused = scheduler._paused
    plan.lastAutomaticEnabled = automaticEnabled
    return
  end

  local advancedSnapshot = scheduler._pauseSlot and scheduler._pauseSlot.advancedOccurrence or nil
  if advancedSnapshot and tonumber(advancedSnapshot.timestamp) <= now then
    FugSchedulerRuntime.queueClearAdvancedOccurrence(plan, "scheduled time reached")
  end

  local elapsed = now - plan.lastObservedTimestamp
  local previousObservedTimestamp = plan.lastObservedTimestamp
  local previousActiveOccurrenceKey = plan.activeOccurrenceKey
  if elapsed < 0 then
    FugSchedulerRuntime.positionPlanCursor(plan, now)
    FugSchedulerRuntime.applyPersistedAdvance(plan, now)
    local currentKey = FugSchedulerRuntime.occurrenceKey(plan.currentOccurrence)
    local allowed = automaticEnabled and scheduler._enabled and not scheduler._paused
    if allowed and currentKey ~= previousActiveOccurrenceKey then
      FugSchedulerRuntime.restoreCurrentOccurrence(
        scheduler, plan, plan.currentOccurrence, nil, "backward clock jump", now)
    else
      plan.activeOccurrence = plan.currentOccurrence
      plan.activeOccurrenceKey = currentKey
      plan.lastTransitionReason = "Clock moved backwards"
      if allowed then
        FugSchedulerRuntime.scheduleRepeats(plan, plan.currentOccurrence, now)
      else
        FugSchedulerRuntime.clearRepeats(plan)
      end
    end
    FugSchedulerRuntime.setExecutionMessage(
      "Clock moved backwards; current state reconciled without replaying one-shots",
      LogLevel.INFO,
      {schedulerLabel = scheduler.label, schedulerId = scheduler.id, reason = "clock moved backwards"}
    )
  elseif elapsed > FugSchedulerRuntime.normalEdgeMaxDelaySeconds then
    FugSchedulerRuntime.positionPlanCursor(plan, now)
    FugSchedulerRuntime.applyPersistedAdvance(plan, now)
    local currentKey = FugSchedulerRuntime.occurrenceKey(plan.currentOccurrence)
    FugSchedulerRuntime.clearRepeats(plan)
    local expiry = FugSchedulerRuntime.pauseExpiryForPoll(plan, {}, now)
    if expiry then FugSchedulerRuntime.expirePlanPause(plan, expiry.reason) end
    local allowed = automaticEnabled and scheduler._enabled and not scheduler._paused
    if allowed then
      if expiry then
        FugSchedulerRuntime.restoreCurrentOccurrence(
          scheduler, plan, plan.currentOccurrence, "fireOnResume",
          "pause expired after clock discontinuity", now)
      elseif currentKey ~= previousActiveOccurrenceKey then
        FugSchedulerRuntime.restoreCurrentOccurrence(
          scheduler, plan, plan.currentOccurrence, nil, "forward clock jump or delayed poll", now)
      else
        plan.activeOccurrence = plan.currentOccurrence
        plan.activeOccurrenceKey = currentKey
        plan.lastTransitionReason = "Forward clock jump within current Event"
        FugSchedulerRuntime.scheduleRepeats(plan, plan.currentOccurrence, now)
      end
      if not expiry then
        FugSchedulerRuntime.recoverCurrentOneShots(
          scheduler, plan, plan.currentOccurrence, "clock-jump late recovery", now,
          previousObservedTimestamp)
      end
    else
      plan.activeOccurrence = plan.currentOccurrence
      plan.activeOccurrenceKey = currentKey
      plan.lastTransitionReason = "Forward clock jump while execution blocked"
    end
    FugSchedulerRuntime.setExecutionMessage(
      string.format(
        "%s applied the %d-second one-shot tolerance after a %d-second clock discontinuity",
        scheduler.label, FugSchedulerRuntime.oneShotToleranceSeconds(), elapsed),
      LogLevel.INFO,
      {schedulerLabel = scheduler.label, schedulerId = scheduler.id, reason = "clock discontinuity"}
    )
  else
    local crossed = FugSchedulerRuntime.advancePlanCursor(plan, plan.lastObservedTimestamp, now)
    local expiry = FugSchedulerRuntime.pauseExpiryForPoll(plan, crossed, now)
    if expiry then FugSchedulerRuntime.expirePlanPause(plan, expiry.reason) end

    if not automaticEnabled or not scheduler._enabled then
      plan.activeOccurrence = plan.currentOccurrence
      plan.activeOccurrenceKey = FugSchedulerRuntime.occurrenceKey(plan.currentOccurrence)
      plan.lastTransitionReason = not scheduler._enabled and "Scheduler disabled" or "Master Enable is off"
      FugSchedulerRuntime.clearRepeats(plan)
    elseif scheduler._paused then
      plan.activeOccurrence = plan.currentOccurrence
      plan.activeOccurrenceKey = FugSchedulerRuntime.occurrenceKey(plan.currentOccurrence)
      plan.lastTransitionReason = "Scheduler paused"
      FugSchedulerRuntime.clearRepeats(plan)
    elseif expiry then
      if expiry.resumeIndex then
        for index = expiry.resumeIndex, #crossed do
          FugSchedulerRuntime.executeOccurrence(scheduler, plan, crossed[index], "scheduled edge after pause", now)
        end
      else
        FugSchedulerRuntime.restoreCurrentOccurrence(
          scheduler,
          plan,
          plan.currentOccurrence,
          "fireOnResume",
          "automatic pause resume",
          now
        )
      end
    elseif plan.lastAutomaticEnabled == false and automaticEnabled then
      FugSchedulerRuntime.restoreCurrentOccurrence(scheduler, plan, plan.currentOccurrence, "fireOnStartup", "startup", now)
      FugSchedulerRuntime.recoverCurrentOneShots(
        scheduler, plan, plan.currentOccurrence, "startup late recovery", now, nil)
    elseif plan.lastEnabled == false and scheduler._enabled then
      FugSchedulerRuntime.restoreCurrentOccurrence(scheduler, plan, plan.currentOccurrence, "fireOnStartup", "enabled", now)
      FugSchedulerRuntime.recoverCurrentOneShots(
        scheduler, plan, plan.currentOccurrence, "enable late recovery", now, nil)
    elseif plan.lastPaused == true and not scheduler._paused then
      FugSchedulerRuntime.restoreCurrentOccurrence(scheduler, plan, plan.currentOccurrence, "fireOnResume", "resume", now)
    else
      for _, occurrence in ipairs(crossed) do
        FugSchedulerRuntime.executeOccurrence(scheduler, plan, occurrence, "scheduled edge", now)
      end
      if #crossed == 0 then
        plan.activeOccurrence = plan.currentOccurrence
        plan.activeOccurrenceKey = FugSchedulerRuntime.occurrenceKey(plan.currentOccurrence)
      end
      FugSchedulerRuntime.processRepeats(scheduler, plan, plan.currentOccurrence, now)
    end
  end

  plan.lastObservedTimestamp = now
  plan.lastEnabled = scheduler._enabled
  plan.lastPaused = scheduler._paused
  plan.lastAutomaticEnabled = automaticEnabled
end

-- Measure and isolate one Scheduler timer callback without logging routine polls.
function FugSchedulerRuntime.pollRuntimePlan(schedulerId, generation)
  local plan = FugSchedulerRuntime.runtimePlans[schedulerId]
  if not plan or plan.generation ~= generation then return end
  local started = Timer.Now()
  local previousOccurrenceKey = FugSchedulerRuntime.occurrenceKey(plan.currentOccurrence)
  local previousTransitionReason = plan.lastTransitionReason
  if plan.lastPollElapsedTime and started - plan.lastPollElapsedTime > FugSchedulerRuntime.executionPollSeconds * 1.5 then
    plan.metrics.delayedPollCount = plan.metrics.delayedPollCount + 1
  end
  plan.lastPollElapsedTime = started

  local processOk, processError = pcall(FugSchedulerRuntime.processSchedulerExecution, plan)
  local duration = math.max(0, Timer.Now() - started)
  plan.metrics.pollCount = plan.metrics.pollCount + 1
  plan.metrics.totalPollDuration = plan.metrics.totalPollDuration + duration
  if duration > plan.metrics.maximumPollDuration then plan.metrics.maximumPollDuration = duration end

  if processOk then
    FugSchedulerRuntime.refreshInspectorLiveCountdowns(plan, plan.lastObservedTimestamp)
  end
  if processOk and (previousOccurrenceKey ~= FugSchedulerRuntime.occurrenceKey(plan.currentOccurrence) or
      previousTransitionReason ~= plan.lastTransitionReason) then
    FugSchedulerRuntime.publishLiveRuntimeStatus()
  elseif not processOk then
    plan.lastCallbackResult = "Execution error: " .. tostring(processError)
    FugSchedulerRuntime.setExecutionMessage(
      "Execution error for Scheduler " .. schedulerId .. ": " .. tostring(processError),
      LogLevel.ERROR,
      {schedulerLabel = plan.scheduler.label, schedulerId = schedulerId},
      "Execution engine failed: " .. tostring(processError)
    )
  end
end

-- Keep orphaned callbacks from pre-plan hot loads harmless until their timer is collected.
function FugSchedulerRuntime.executionPoll()
end

-- Start one retained timer with a deliberate first-phase offset, then poll every second.
function FugSchedulerRuntime.startPlanTimer(plan)
  local phase = 0.05 + (((plan.slotNumber - 1) / math.max(1, FugSchedulerRuntime.slotCount())) * 0.90)
  plan.timerPhaseSeconds = phase
  plan.timerPhasePending = true
  plan.timer = Timer.New()
  local schedulerId, generation = plan.schedulerId, plan.generation
  plan.timer.EventHandler = function()
    FugSchedulerRuntime.pollRuntimePlan(schedulerId, generation)
  end
  Timer.CallAfter(function()
    local current = FugSchedulerRuntime.runtimePlans[schedulerId]
    if not current or current.generation ~= generation or not current.timer then return end
    current.timerPhasePending = false
    current.timer:Start(FugSchedulerRuntime.executionPollSeconds)
  end, phase)
end

-- Stop a replaced or deleted plan so its obsolete callback cannot process configuration.
function FugSchedulerRuntime.stopRuntimePlan(plan)
  if plan and plan.timer then plan.timer:Stop() end
  if plan then plan.timer = nil end
end

-- Reconcile a rebuilt plan against its prior Current occurrence without replaying one-shots.
function FugSchedulerRuntime.reconcileRuntimePlan(plan, previousPlan, now)
  if not previousPlan then return end
  FugSchedulerRuntime.positionPlanCursor(plan, now)
  FugSchedulerRuntime.applyPersistedAdvance(plan, now)

  plan.initialized = previousPlan.initialized
  plan.lastObservedTimestamp = now
  plan.lastEnabled = previousPlan.lastEnabled
  plan.lastPaused = previousPlan.lastPaused
  plan.lastAutomaticEnabled = previousPlan.lastAutomaticEnabled
  plan.lastCallbackResult = previousPlan.lastCallbackResult
  plan.activeOccurrence = plan.currentOccurrence
  plan.activeOccurrenceKey = FugSchedulerRuntime.occurrenceKey(plan.currentOccurrence)
  if not previousPlan.initialized then return end

  local scheduler = plan.scheduler
  local allowed = FugSchedulerRuntime.automaticExecutionEnabled() and scheduler._enabled and not scheduler._paused
  local previousKey = FugSchedulerRuntime.occurrenceKey(previousPlan.currentOccurrence)
  local currentKey = FugSchedulerRuntime.occurrenceKey(plan.currentOccurrence)
  if not allowed then
    FugSchedulerRuntime.clearRepeats(plan)
    plan.lastTransitionReason = scheduler._paused and "Scheduler paused" or "Execution blocked after plan rebuild"
  elseif previousPlan.scheduler._enabled == false and scheduler._enabled then
    FugSchedulerRuntime.restoreCurrentOccurrence(scheduler, plan, plan.currentOccurrence, "fireOnStartup", "enabled", now)
  elseif previousPlan.scheduler._paused == true and not scheduler._paused then
    FugSchedulerRuntime.restoreCurrentOccurrence(scheduler, plan, plan.currentOccurrence, "fireOnResume", "resume", now)
  elseif previousKey ~= currentKey then
    FugSchedulerRuntime.restoreCurrentOccurrence(scheduler, plan, plan.currentOccurrence, nil, "schedule change", now)
  else
    plan.lastTransitionReason = "Plan rebuilt; Current occurrence unchanged"
    FugSchedulerRuntime.scheduleRepeats(plan, plan.currentOccurrence, now)
  end
end

-- Re-resolve one active Event-targeted pause after its Scheduler configuration changes.
function FugSchedulerRuntime.refreshPlanPauseTarget(plan, now)
  local slot = plan and plan.scheduler and plan.scheduler._pauseSlot or nil
  local intent = slot and slot.paused and slot.pauseIntent or nil
  if not intent or (intent.mode ~= "NextEvent" and intent.mode ~= "ThroughDay") then return false end
  if intent.target and tonumber(intent.target.timestamp) and intent.target.timestamp <= now then return false end
  local target, targetError = FugSchedulerRuntime.resolvePauseTarget(
    plan.scheduler,
    intent.mode,
    now,
    intent.notBeforeDate
  )
  if not target then
    plan.lastTransitionReason = "Pause target unavailable: " .. tostring(targetError)
    return false
  end
  local previousKey = FugSchedulerRuntime.occurrenceKey(intent.target)
  local targetKey = FugSchedulerRuntime.occurrenceKey(target)
  if previousKey == targetKey then return false end
  intent.target = target
  plan.lastTransitionReason = "Active pause target updated after schedule change"
  return true
end

-- Reuse unchanged plans and create timers only for assigned runnable Scheduler Slots.
function FugSchedulerRuntime.synchronizeRuntimePlans(schedule)
  local existing, nextPlans, assigned = FugSchedulerRuntime.runtimePlans, {}, {}
  local now = FugSchedulerRuntime.executionNow()
  for _, slot in ipairs(schedule.schedulerSlots) do
    if slot.schedulerId then table.insert(assigned, schedule._schedulersById[slot.schedulerId]) end
  end
  for schedulerIndex, scheduler in ipairs(assigned) do
    local previousPlan = existing[scheduler.id]
    if previousPlan and previousPlan.slotNumber == scheduler._slotNumber and
        FugSchedulerRuntime.persistedEqual(previousPlan.scheduler, scheduler) and
        FugSchedulerRuntime.persistedEqual(
          previousPlan.scheduler._pauseSlot and previousPlan.scheduler._pauseSlot.advancedOccurrence or nil,
          scheduler._pauseSlot and scheduler._pauseSlot.advancedOccurrence or nil
        ) then
      previousPlan.scheduler = scheduler
      previousPlan.configurationRevision = schedule.revision
      nextPlans[scheduler.id] = previousPlan
    else
      local plan = FugSchedulerRuntime.createRuntimePlan(scheduler, schedule.revision)
      nextPlans[scheduler.id] = plan
      FugSchedulerRuntime.runtimePlans = nextPlans
      FugSchedulerRuntime.reconcileRuntimePlan(plan, previousPlan, now)
      if previousPlan then FugSchedulerRuntime.stopRuntimePlan(previousPlan) end
      FugSchedulerRuntime.startPlanTimer(plan)
    end
  end
  for schedulerId, plan in pairs(existing) do
    if not nextPlans[schedulerId] then FugSchedulerRuntime.stopRuntimePlan(plan) end
  end
  FugSchedulerRuntime.runtimePlans = nextPlans
  local pauseTargetChanged = false
  for _, plan in pairs(nextPlans) do
    if FugSchedulerRuntime.refreshPlanPauseTarget(plan, now) then pauseTargetChanged = true end
  end
  if pauseTargetChanged then
    local scheduleSnapshot = schedule
    Timer.CallAfter(function()
      if FugSchedulerRuntime.activeSchedule == scheduleSnapshot then
        FugSchedulerRuntime.persistActiveScheduleSnapshot()
        FugSchedulerRuntime.refreshSlotControls()
        FugSchedulerRuntime.refreshInspector()
      end
    end, 0.02)
  end
end

-- Convert one Event occurrence into the stable machine-readable status contract.
function FugSchedulerRuntime.eventStatus(item)
  if not item then return nil end

  local actions = {}
  for actionIndex, eventAction in ipairs(item.event.actions or {}) do
    local registeredAction = FugSchedulerRuntime.actionsById[eventAction.actionId]
    table.insert(actions, {
      order = actionIndex,
      actionId = eventAction.actionId,
      actionLabel = registeredAction and registeredAction.label or eventAction.actionId,
      available = registeredAction ~= nil,
      enabled = eventAction.enabled ~= false,
      oneShot = eventAction.oneShot == true,
      fireOnStartup = eventAction.fireOnStartup == true,
      fireOnResume = eventAction.fireOnResume == true,
      repeatSeconds = eventAction.repeatSeconds
    })
  end

  FugSchedulerRuntime.markJsonArray(actions)
  return {
    id = item.event.id,
    label = item.event.label,
    date = item.date,
    time = item.time,
    scheduledTime = os.date("%Y-%m-%d %H:%M:%S", item.timestamp),
    timestamp = item.timestamp,
    dayPatternId = item.dayPattern.id,
    dayPatternLabel = item.dayPattern.label,
    actions = actions
  }
end

-- Convert the resolved Day Pattern into a compact status view for integrations.
function FugSchedulerRuntime.dayPatternStatus(dayPattern)
  if not dayPattern then return nil end
  local events = {}
  for _, event in ipairs(dayPattern.events or {}) do
    local actionIds = {}
    for _, eventAction in ipairs(event.actions or {}) do table.insert(actionIds, eventAction.actionId) end
    FugSchedulerRuntime.markJsonArray(actionIds)
    table.insert(events, {id = event.id, label = event.label, time = event.time, actionIds = actionIds})
  end
  FugSchedulerRuntime.markJsonArray(events)
  return {id = dayPattern.id, label = dayPattern.label, events = events}
end

-- Build one Scheduler's independent status entry from its resolver result.
function FugSchedulerRuntime.buildSchedulerStatus(scheduler, result, resolveError)
  if resolveError then
    return {
      slot = scheduler._slotNumber,
      schedulerId = scheduler.id,
      label = scheduler.label,
      enabled = scheduler._enabled,
      paused = scheduler._paused,
      pause = {
        mode = scheduler._pauseSlot and scheduler._pauseSlot.pauseMode or "Manual",
        active = scheduler._paused,
        intent = scheduler._pauseSlot and FugSchedulerRuntime.copyPersisted(scheduler._pauseSlot.pauseIntent) or nil
      },
      manualAdvance = scheduler._pauseSlot and
        FugSchedulerRuntime.copyPersisted(scheduler._pauseSlot.advancedOccurrence) or nil,
      health = {state = "Error", message = tostring(resolveError)}
    }
  end

  local nextTimestamp = result.next and result.next.timestamp or nil
  local executionState = FugSchedulerRuntime.executionState(scheduler.id)
  local repeatCount = 0
  for _ in pairs(executionState and executionState.repeatDeadlines or {}) do repeatCount = repeatCount + 1 end
  local metrics = executionState and executionState.metrics or {}
  local averagePollDuration = metrics.pollCount and metrics.pollCount > 0 and
    (metrics.totalPollDuration / metrics.pollCount) or 0
  return {
    slot = scheduler._slotNumber,
    schedulerId = scheduler.id,
    label = scheduler.label,
    enabled = scheduler._enabled,
    paused = scheduler._paused,
    pause = {
      mode = scheduler._pauseSlot and scheduler._pauseSlot.pauseMode or "Manual",
      modeLabel = PauseModes[scheduler._pauseSlot and scheduler._pauseSlot.pauseMode or "Manual"].label,
      abbreviation = FugSchedulerRuntime.pauseModeAbbreviation(
        scheduler._pauseSlot and scheduler._pauseSlot.pauseMode or "Manual"
      ),
      active = scheduler._paused,
      durationMinutes = scheduler._pauseSlot and scheduler._pauseSlot.pauseDurationMinutes or 60,
      untilTime = scheduler._pauseSlot and scheduler._pauseSlot.pauseUntilTime or "",
      intent = scheduler._pauseSlot and FugSchedulerRuntime.copyPersisted(scheduler._pauseSlot.pauseIntent) or nil,
      status = FugSchedulerRuntime.pauseStatusText(scheduler._pauseSlot),
      target = FugSchedulerRuntime.pauseTargetText(scheduler._pauseSlot)
    },
    manualAdvance = scheduler._pauseSlot and
      FugSchedulerRuntime.copyPersisted(scheduler._pauseSlot.advancedOccurrence) or nil,
    health = {state = "OK", message = ""},
    resolution = {
      date = result.targetDate,
      source = result.resolutionSource,
      sourceType = result.resolutionRule and result.resolutionRule.type or nil,
      sourceId = result.resolutionRule and result.resolutionRule.id or nil,
      dayPatternId = result.resolvedDayPattern and result.resolvedDayPattern.id or nil,
      dayPatternLabel = result.resolvedDayPattern and result.resolvedDayPattern.label or nil
    },
    resolvedDayPattern = FugSchedulerRuntime.dayPatternStatus(result.resolvedDayPattern),
    execution = {
      allowed = FugSchedulerRuntime.automaticExecutionEnabled() and scheduler._enabled and not scheduler._paused,
      initialized = executionState and executionState.initialized or false,
      activeOccurrence = FugSchedulerRuntime.eventStatus(executionState and executionState.activeOccurrence or nil),
      activeRepeatCount = repeatCount,
      lastObservedTime = executionState and executionState.lastObservedTimestamp and
        os.date("%Y-%m-%d %H:%M:%S", executionState.lastObservedTimestamp) or nil,
      lastTransitionReason = executionState and executionState.lastTransitionReason or "No runtime plan",
      lastCallbackResult = executionState and executionState.lastCallbackResult or "None",
      planGeneration = executionState and executionState.generation or nil,
      configurationRevision = executionState and executionState.configurationRevision or nil,
      timerPhaseSeconds = executionState and executionState.timerPhaseSeconds or nil,
      performance = {
        pollCount = metrics.pollCount or 0,
        averagePollDurationSeconds = averagePollDuration,
        maximumPollDurationSeconds = metrics.maximumPollDuration or 0,
        delayedPollCount = metrics.delayedPollCount or 0,
        planRebuildDurationSeconds = metrics.planRebuildDuration or 0,
        eventCount = metrics.eventCount or 0,
        actionCount = metrics.actionCount or 0
      }
    },
    previousEvent = FugSchedulerRuntime.eventStatus(result.previous),
    currentEvent = FugSchedulerRuntime.eventStatus(result.current),
    nextEvent = FugSchedulerRuntime.eventStatus(result.next),
    nextTransitionSeconds = nextTimestamp and math.max(0, math.floor(nextTimestamp - result.timestamp)) or nil,
    nextTransitionCountdown = FugSchedulerRuntime.formatCountdown(result.timestamp, nextTimestamp)
  }
end

-- Publish the complete multi-Scheduler status snapshot for third-party integrations.
function FugSchedulerRuntime.publishGlobalStatus(timestamp, schedulerStatuses, hasResolutionError)
  local performance = {
    schedulerCount = 0,
    eventCount = 0,
    actionCount = 0,
    pollCount = 0,
    averagePollDurationSeconds = 0,
    maximumPollDurationSeconds = 0,
    delayedPollCount = 0,
    totalPlanRebuildDurationSeconds = 0
  }
  local totalPollDuration = 0
  for _, plan in pairs(FugSchedulerRuntime.runtimePlans) do
    local metrics = plan.metrics or {}
    performance.schedulerCount = performance.schedulerCount + 1
    performance.eventCount = performance.eventCount + (metrics.eventCount or 0)
    performance.actionCount = performance.actionCount + (metrics.actionCount or 0)
    performance.pollCount = performance.pollCount + (metrics.pollCount or 0)
    totalPollDuration = totalPollDuration + (metrics.totalPollDuration or 0)
    performance.maximumPollDurationSeconds = math.max(
      performance.maximumPollDurationSeconds,
      metrics.maximumPollDuration or 0
    )
    performance.delayedPollCount = performance.delayedPollCount + (metrics.delayedPollCount or 0)
    performance.totalPlanRebuildDurationSeconds = performance.totalPlanRebuildDurationSeconds +
      (metrics.planRebuildDuration or 0)
  end
  if performance.pollCount > 0 then
    performance.averagePollDurationSeconds = totalPollDuration / performance.pollCount
  end

  FugSchedulerRuntime.markJsonArray(schedulerStatuses)
  local status = {
    schemaVersion = 1,
    generatedAt = os.date("%Y-%m-%d %H:%M:%S"),
    resolvedFor = os.date("%Y-%m-%d %H:%M:%S", timestamp),
    configurationRevision = FugSchedulerRuntime.activeSchedule and FugSchedulerRuntime.activeSchedule.revision or nil,
    health = {
      state = hasResolutionError and "Error" or "OK",
      configurationValid = FugSchedulerRuntime.activeSchedule ~= nil,
      actionRegistryValid = #FugSchedulerRuntime.orderedActions > 0,
      warningCount = #FugSchedulerRuntime.scheduleWarnings
    },
    automaticExecutionEnabled = Controls.AutomaticExecutionEnabled and Controls.AutomaticExecutionEnabled.Boolean == true or false,
    oneShotPolicy = {
      lateToleranceSeconds = FugSchedulerRuntime.oneShotToleranceSeconds(),
      receiptCount = FugSchedulerRuntime.oneShotLedger and #(FugSchedulerRuntime.oneShotLedger.receipts or {}) or 0,
      receiptRetentionSeconds = FugSchedulerRuntime.oneShotLedgerRetentionSeconds,
      receiptMaximumCount = FugSchedulerRuntime.oneShotLedgerMaximumReceipts
    },
    performance = performance,
    slots = schedulerStatuses
  }

  FugSchedulerStatus = status
  FugSchedulerRuntime.globalStatus = status
  FugSchedulerRuntime.setText("GlobalSchedulerSlotStatus", FugSchedulerRuntime.encodeJson(status))
  FugSchedulerRuntime.setText("AssignedSchedulerSlotCount", tostring(#schedulerStatuses))
  FugSchedulerRuntime.refreshSlotControls()
  FugSchedulerRuntime.refreshInspector()
end

-- Publish live cached plan state after an execution/lifecycle transition without detached resolution.
function FugSchedulerRuntime.publishLiveRuntimeStatus()
  if not FugSchedulerRuntime.activeSchedule then return end
  if Controls.TestDateTime and (Controls.TestDateTime.String or "") ~= "" then return end
  local schedulerStatuses = {}
  local resultsById = {}
  local resolvedTimestamp = FugSchedulerRuntime.executionNow()
  for _, slot in ipairs(FugSchedulerRuntime.activeSchedule.schedulerSlots) do
    local scheduler = slot.schedulerId and FugSchedulerRuntime.activeSchedule._schedulersById[slot.schedulerId] or nil
    local plan = scheduler and FugSchedulerRuntime.runtimePlans[scheduler.id] or nil
    if scheduler and plan then
      local timestamp = plan.lastObservedTimestamp or resolvedTimestamp
      local result = FugSchedulerRuntime.planResolutionResult(plan, timestamp)
      resultsById[scheduler.id] = result
      table.insert(schedulerStatuses, FugSchedulerRuntime.buildSchedulerStatus(scheduler, result, nil))
    end
  end
  FugSchedulerRuntime.resolutionResultsById = resultsById
  FugSchedulerRuntime.publishGlobalStatus(resolvedTimestamp, schedulerStatuses, false)
end

-- Publish the selected Scheduler's resolver result to human-readable status controls.
function FugSchedulerRuntime.publishResolution(scheduler, result)
  FugSchedulerRuntime.setText("ResolutionSource", result.resolutionSource or "None")
  FugSchedulerRuntime.setText("ResolvedDayPattern", result.resolvedDayPattern and result.resolvedDayPattern.label or "None")
  FugSchedulerRuntime.setText("PreviousEvent", FugSchedulerRuntime.formatEvent(result.previous))
  FugSchedulerRuntime.setText("CurrentEvent", FugSchedulerRuntime.formatEvent(result.current))
  FugSchedulerRuntime.setText("CurrentEventActions", FugSchedulerRuntime.formatEventActions(result.current))
  FugSchedulerRuntime.refreshEventActionViewer("CurrentEventActionsViewer", result.current)
  FugSchedulerRuntime.setText("NextEvent", FugSchedulerRuntime.formatEvent(result.next))
  FugSchedulerRuntime.setText("NextEventActions", FugSchedulerRuntime.formatEventActions(result.next))
  FugSchedulerRuntime.refreshEventActionViewer("NextEventActionsViewer", result.next)
  FugSchedulerRuntime.setText("NextEventTime", result.next and os.date("%Y-%m-%d %H:%M", result.next.timestamp) or "N/A")
  FugSchedulerRuntime.setText("Countdown", FugSchedulerRuntime.formatCountdown(result.timestamp, result.next and result.next.timestamp or nil))
end

-- Resolve every configured Scheduler at TestDateTime and publish aggregate plus selected status.
function FugSchedulerRuntime.resolveSelectedTime()
  if not FugSchedulerRuntime.activeSchedule then
    FugSchedulerRuntime.setText("ScheduleStatus", "No valid Schedule is loaded")
    return false
  end

  local requested = Controls.TestDateTime and Controls.TestDateTime.String or ""
  local timestamp, parseError = FugSchedulerRuntime.parseDateTime(requested)
  if not timestamp then
    local message = "Test date/time error: " .. tostring(parseError)
    FugSchedulerRuntime.setText("ScheduleStatus", message)
    FugSchedulerRuntime.logLine(message, LogLevel.ERROR)
    return false
  end

  local resultsById = {}
  local schedulerStatuses = {}
  local hasResolutionError = false
  for _, slot in ipairs(FugSchedulerRuntime.activeSchedule.schedulerSlots) do
    local scheduler = slot.schedulerId and FugSchedulerRuntime.activeSchedule._schedulersById[slot.schedulerId] or nil
    if scheduler then
    local resolveOk, result = pcall(function()
      local plan = FugSchedulerRuntime.runtimePlans[scheduler.id]
      if requested == "" and plan and plan.currentOccurrence then
        return FugSchedulerRuntime.planResolutionResult(plan, timestamp)
      end
      return FugSchedulerRuntime.resolveAt(scheduler, timestamp)
    end)
    if resolveOk then
      resultsById[scheduler.id] = result
      table.insert(schedulerStatuses, FugSchedulerRuntime.buildSchedulerStatus(scheduler, result, nil))
    else
      hasResolutionError = true
      table.insert(schedulerStatuses, FugSchedulerRuntime.buildSchedulerStatus(scheduler, nil, result))
      FugSchedulerRuntime.logLine(
        "Resolution failed: " .. tostring(result),
        LogLevel.ERROR,
        {schedulerLabel = scheduler.label, schedulerId = scheduler.id}
      )
    end
    end
  end

  FugSchedulerRuntime.resolutionResultsById = resultsById
  FugSchedulerRuntime.publishGlobalStatus(timestamp, schedulerStatuses, hasResolutionError)

  local _, selected = FugSchedulerRuntime.slotAssignment(FugSchedulerRuntime.selectedSlotNumber or 1)
  local selectedResult = selected and resultsById[selected.id] or nil
  if selected and selectedResult then
    FugSchedulerRuntime.publishResolution(selected, selectedResult)
  elseif selected then
    FugSchedulerRuntime.setText("ScheduleStatus", "Resolution failed for selected Scheduler " .. selected.id)
  end
  return not hasResolutionError
end

-- Decode, validate, and atomically install ScheduleData before resolving it.
function FugSchedulerRuntime.reloadSchedule()
  local source = Controls.ScheduleData and Controls.ScheduleData.String or ""
  if source == "" then
    FugSchedulerRuntime.setText("ScheduleStatus", "Waiting for ScheduleData")
    return false
  end

  local decodeOk, decoded, decodeError = pcall(FugSchedulerRuntime.json.decode, source)
  if not decodeOk then
    local message = "Schedule JSON error: " .. tostring(decoded)
    FugSchedulerRuntime.setText("ScheduleStatus", message)
    FugSchedulerRuntime.logLine(message, LogLevel.ERROR)
    return false
  end
  if decoded == nil then
    local message = "Schedule JSON error: " .. tostring(decodeError)
    FugSchedulerRuntime.setText("ScheduleStatus", message)
    FugSchedulerRuntime.logLine(message, LogLevel.ERROR)
    return false
  end

  local validated, warnings, validationError = FugSchedulerRuntime.validateSchedule(decoded)
  if not validated then
    local message = "Schedule validation error: " .. tostring(validationError)
    FugSchedulerRuntime.setText("ScheduleStatus", message)
    FugSchedulerRuntime.logLine(message, LogLevel.ERROR)
    return false
  end

  FugSchedulerRuntime.installValidatedSchedule(
    validated,
    warnings,
    FugSchedulerRuntime.selectedSchedulerId,
    "Loaded"
  )
  return true
end

-- Refresh aggregate state and report whether the global Master Enable is on.
function FugSchedulerRuntime.refreshStatus()
  local schedulerCount, enabledCount = 0, 0
  if FugSchedulerRuntime.activeSchedule then
    for _, slot in ipairs(FugSchedulerRuntime.activeSchedule.schedulerSlots) do
      if slot.schedulerId then
        schedulerCount = schedulerCount + 1
        if slot.enabled then enabledCount = enabledCount + 1 end
      end
    end
  end
  local executionState = FugSchedulerRuntime.automaticExecutionEnabled() and "ARMED" or "OFF"
  FugSchedulerRuntime.setText("Status", string.format(
    "Scheduler ready; %d/%d assigned Slots enabled; Master Enable %s",
    enabledCount,
    schedulerCount,
    executionState
  ))
end

-- Return an empty schema-v2 catalogue whose schedules remain opaque JSON strings.
function FugSchedulerRuntime.emptyControlBackupCatalogue()
  local configurations = {}
  FugSchedulerRuntime.markJsonArray(configurations)
  return {schemaVersion = 2, configurations = configurations}
end

-- Decode catalogue metadata and schedule strings only after an explicit Admin action.
function FugSchedulerRuntime.loadControlBackupCatalogue()
  local source = Controls.ConfigurationBackupCatalog and Controls.ConfigurationBackupCatalog.String or ""
  FugSchedulerRuntime.ignoredPreviousBackupCatalogue = false
  if source == "" then return FugSchedulerRuntime.emptyControlBackupCatalogue(), nil end

  -- The previous schema held decoded schedule objects and can be very large. Identify it without decoding it.
  if string.find(source, '"schemaVersion"%s*:%s*1') then
    FugSchedulerRuntime.ignoredPreviousBackupCatalogue = true
    return FugSchedulerRuntime.emptyControlBackupCatalogue(), nil
  end

  local decodeOk, candidate, decodeError = pcall(FugSchedulerRuntime.json.decode, source)
  if not decodeOk then return nil, tostring(candidate) end
  if candidate == nil then return nil, tostring(decodeError) end
  if type(candidate) ~= "table" or candidate.schemaVersion ~= 2 or type(candidate.configurations) ~= "table" then
    return nil, "Saved Configuration catalogue schema is invalid"
  end
  if #candidate.configurations > FugSchedulerRuntime.backupCatalogueMaximum then
    return nil, "Saved Configuration catalogue exceeds the ten-backup limit"
  end

  local catalogue = FugSchedulerRuntime.emptyControlBackupCatalogue()
  local ids, names = {}, {}
  for index, configuration in ipairs(candidate.configurations) do
    if type(configuration) ~= "table" then
      return nil, "Saved Configuration " .. index .. " metadata is invalid"
    end
    local id = tostring(configuration.id or "")
    local name = string.match(tostring(configuration.name or ""), "^%s*(.-)%s*$") or ""
    local scheduleJson = configuration.scheduleJson
    if id == "" or name == "" or ids[id] or names[name] then
      return nil, "Saved Configuration metadata is missing or duplicated"
    end
    if type(scheduleJson) ~= "string" or scheduleJson == "" then
      return nil, "Saved Configuration " .. name .. " has no schedule JSON"
    end
    ids[id], names[name] = true, true
    table.insert(catalogue.configurations, {
      id = id,
      name = name,
      savedAt = tostring(configuration.savedAt or "Unknown"),
      scheduleJson = scheduleJson
    })
  end
  FugSchedulerRuntime.markJsonArray(catalogue.configurations)
  return catalogue, nil
end

-- Rebuild lightweight list metadata without parsing any stored schedule JSON.
function FugSchedulerRuntime.rebuildBackupEntries()
  local entries = {}
  for _, item in ipairs(FugSchedulerRuntime.backupCatalog and FugSchedulerRuntime.backupCatalog.configurations or {}) do
    table.insert(entries, {
      id = item.id,
      name = item.name,
      savedAt = item.savedAt,
      scheduleLength = #item.scheduleJson
    })
  end
  FugSchedulerRuntime.backupEntries = entries
end

-- Return one Saved Configuration metadata row by stable ID.
function FugSchedulerRuntime.backupById(id)
  for _, entry in ipairs(FugSchedulerRuntime.backupEntries or {}) do
    if entry.id == id then return entry end
  end
  return nil
end

-- Return one catalogue item, including its still-opaque schedule JSON, by stable ID.
function FugSchedulerRuntime.catalogueBackupById(id)
  for _, item in ipairs(FugSchedulerRuntime.backupCatalog and FugSchedulerRuntime.backupCatalog.configurations or {}) do
    if item.id == id then return item end
  end
  return nil
end

-- Describe metadata only; selecting a backup never parses or validates its schedule.
function FugSchedulerRuntime.backupSummary(entry)
  if not entry then return "Select a Saved Configuration." end
  return string.format(
    "%s\nSaved %s\nStored schedule JSON: %d characters\nConfiguration is parsed and validated only after confirmed Load.",
    entry.name,
    entry.savedAt,
    tonumber(entry.scheduleLength) or 0
  )
end

-- Refresh Saved Configuration controls from catalogue metadata only.
function FugSchedulerRuntime.refreshBackupControls(message)
  local choices = {}
  for _, entry in ipairs(FugSchedulerRuntime.backupEntries or {}) do
    table.insert(choices, {Text = entry.name .. " — " .. entry.savedAt, Id = entry.id})
  end

  FugSchedulerRuntime.updatingBackupControls = true
  if Controls.ConfigurationBackupSelect then
    Controls.ConfigurationBackupSelect.Choices = choices
    local selected = FugSchedulerRuntime.backupById(FugSchedulerRuntime.selectedBackupId) or
      FugSchedulerRuntime.backupEntries[1]
    FugSchedulerRuntime.selectedBackupId = selected and selected.id or nil
    Controls.ConfigurationBackupSelect.String = selected and
      FugSchedulerRuntime.encodeChoice(selected.name .. " — " .. selected.savedAt, selected.id) or ""
    if Controls.ConfigurationBackupName and selected then Controls.ConfigurationBackupName.String = selected.name end
  end
  local selected = FugSchedulerRuntime.backupById(FugSchedulerRuntime.selectedBackupId)
  if Controls.LoadConfigurationBackup then Controls.LoadConfigurationBackup.IsDisabled = selected == nil end
  if Controls.DeleteConfigurationBackup then Controls.DeleteConfigurationBackup.IsDisabled = selected == nil end
  if Controls.ExportConfigurationBackup then Controls.ExportConfigurationBackup.IsDisabled = selected == nil end
  if Controls.SaveConfigurationBackupFile then
    Controls.SaveConfigurationBackupFile.IsDisabled = selected == nil or (System and System.IsEmulating)
  end
  local armed = FugSchedulerRuntime.pendingBackupAction ~= nil
  if Controls.ConfirmConfigurationBackupAction then Controls.ConfirmConfigurationBackupAction.IsDisabled = not armed end
  if Controls.CancelConfigurationBackupAction then Controls.CancelConfigurationBackupAction.IsDisabled = not armed end
  FugSchedulerRuntime.updatingBackupControls = false

  local count = #(FugSchedulerRuntime.backupEntries or {})
  FugSchedulerRuntime.setText("ConfigurationBackupSummary", FugSchedulerRuntime.backupSummary(selected))
  FugSchedulerRuntime.setText(
    "ConfigurationBackupCatalogStatus",
    FugSchedulerRuntime.backupsScanned and string.format(
      "Persistent catalogue: %d/%d backups | %d characters",
      count,
      FugSchedulerRuntime.backupCatalogueMaximum,
      #(Controls.ConfigurationBackupCatalog and Controls.ConfigurationBackupCatalog.String or "")
    ) or "Persistent catalogue not loaded"
  )
  FugSchedulerRuntime.setText(
    "ConfigurationBackupStatus",
    message or (FugSchedulerRuntime.backupsScanned and string.format(
      "%d/%d Saved Configuration%s",
      count,
      FugSchedulerRuntime.backupCatalogueMaximum,
      count == 1 and "" or "s"
    ) or "Saved Configurations are loading")
  )
end

-- Initialise Admin controls without reading the persistent catalogue or physical files.
function FugSchedulerRuntime.initialiseBackupAdministration()
  FugSchedulerRuntime.backupCatalog = nil
  FugSchedulerRuntime.backupEntries = {}
  FugSchedulerRuntime.selectedBackupId = nil
  FugSchedulerRuntime.backupsScanned = false
  FugSchedulerRuntime.pendingBackupAction = nil
  FugSchedulerRuntime.backupFileEntries = {}
  FugSchedulerRuntime.selectedBackupFileId = nil
  if Controls.ConfigurationBackupSelect then Controls.ConfigurationBackupSelect.Choices = {} end
  if Controls.ConfigurationBackupFileSelect then Controls.ConfigurationBackupFileSelect.Choices = {} end
  if Controls.RefreshConfigurationBackupFiles then Controls.RefreshConfigurationBackupFiles.IsDisabled = System and System.IsEmulating end
  if Controls.SaveConfigurationBackupFile then Controls.SaveConfigurationBackupFile.IsDisabled = true end
  if Controls.ImportConfigurationBackupFile then Controls.ImportConfigurationBackupFile.IsDisabled = true end
  FugSchedulerRuntime.setText(
    "ConfigurationBackupFileStatus",
    System and System.IsEmulating and
      "Backup files are unavailable in Designer Emulator; use the JSON clipboard for portable transfer." or
      "Backup files not scanned; press Refresh Files."
  )
  FugSchedulerRuntime.refreshBackupControls("Loading Saved Configuration catalogue after scheduler startup")
  FugSchedulerRuntime.scheduleBackupRefresh("Saved Configurations refreshed after scheduler startup")
end

-- Defer catalogue decoding into its own generation-checked execution slice.
function FugSchedulerRuntime.scheduleBackupRefresh(message)
  FugSchedulerRuntime.backupRefreshGeneration = FugSchedulerRuntime.backupRefreshGeneration + 1
  local refreshGeneration = FugSchedulerRuntime.backupRefreshGeneration
  local runtime = FugSchedulerRuntime
  Timer.CallAfter(function()
    if runtime ~= FugSchedulerRuntime or refreshGeneration ~= runtime.backupRefreshGeneration then return end
    runtime.refreshBackupList(message)
  end, 0.05)
end

-- Defer a filename-only physical backup scan so startup and configuration actions remain lightweight.
function FugSchedulerRuntime.scheduleBackupFileRefresh(message, delaySeconds)
  FugSchedulerRuntime.backupFileRefreshGeneration = FugSchedulerRuntime.backupFileRefreshGeneration + 1
  local refreshGeneration = FugSchedulerRuntime.backupFileRefreshGeneration
  local runtime = FugSchedulerRuntime
  Timer.CallAfter(function()
    if runtime ~= FugSchedulerRuntime or refreshGeneration ~= runtime.backupFileRefreshGeneration then return end
    runtime.refreshBackupFileList(message)
  end, tonumber(delaySeconds) or 0.05)
end

-- Load catalogue metadata and opaque schedule strings without parsing any stored schedule.
function FugSchedulerRuntime.refreshBackupList(message)
  local catalogue, catalogueError = FugSchedulerRuntime.loadControlBackupCatalogue()
  if not catalogue then
    FugSchedulerRuntime.refreshBackupControls("Saved Configuration refresh failed: " .. tostring(catalogueError))
    return false
  end
  FugSchedulerRuntime.backupCatalog = catalogue
  FugSchedulerRuntime.rebuildBackupEntries()
  FugSchedulerRuntime.backupsScanned = true
  FugSchedulerRuntime.pendingBackupAction = nil
  local refreshMessage = message
  if not refreshMessage and FugSchedulerRuntime.ignoredPreviousBackupCatalogue then
    refreshMessage = "Previous catalogue format ignored; the first save creates the new ten-backup catalogue"
  end
  FugSchedulerRuntime.refreshBackupControls(refreshMessage)
  FugSchedulerRuntime.scheduleBackupFileRefresh("Backup files refreshed after Saved Configuration refresh")
  return true
end

-- Update metadata-only selection state without opening the selected schedule.
function FugSchedulerRuntime.inspectSelectedBackup()
  local selected = FugSchedulerRuntime.backupById(FugSchedulerRuntime.selectedBackupId)
  FugSchedulerRuntime.refreshBackupControls(selected and "Saved Configuration selected" or "Select a Saved Configuration")
  return selected ~= nil
end

-- Ensure an explicit Admin action has loaded the persistent catalogue.
function FugSchedulerRuntime.ensureBackupCatalogueLoaded()
  if FugSchedulerRuntime.backupCatalog then return true end
  return FugSchedulerRuntime.refreshBackupList()
end

-- Persist a schema-v2 catalogue while retaining every schedule as an opaque string.
function FugSchedulerRuntime.persistControlBackupCatalogue(catalogue, message)
  if #catalogue.configurations > FugSchedulerRuntime.backupCatalogueMaximum then
    FugSchedulerRuntime.refreshBackupControls("Save rejected: maximum of 10 Saved Configurations reached")
    return false
  end
  catalogue.schemaVersion = 2
  FugSchedulerRuntime.markJsonArray(catalogue.configurations)
  local serialized = FugSchedulerRuntime.encodeJson(catalogue)
  if serialized == "" then
    FugSchedulerRuntime.refreshBackupControls("Saved Configuration catalogue serialization failed")
    return false
  end
  FugSchedulerRuntime.writingBackupCatalog = true
  local writeOk, writeError = pcall(function() Controls.ConfigurationBackupCatalog.String = serialized end)
  FugSchedulerRuntime.writingBackupCatalog = false
  if not writeOk then
    FugSchedulerRuntime.refreshBackupControls("Saved Configuration catalogue write failed: " .. tostring(writeError))
    return false
  end
  FugSchedulerRuntime.backupCatalog = catalogue
  FugSchedulerRuntime.rebuildBackupEntries()
  FugSchedulerRuntime.backupsScanned = true
  FugSchedulerRuntime.refreshBackupControls(message)
  FugSchedulerRuntime.scheduleBackupFileRefresh("Backup files refreshed after Saved Configuration update")
  return true
end

-- Serialize the already validated live schedule for catalogue storage.
function FugSchedulerRuntime.activeScheduleJson()
  if not FugSchedulerRuntime.activeSchedule then return nil, "no active ScheduleData is installed" end
  local persisted = FugSchedulerRuntime.copyPersisted(FugSchedulerRuntime.activeSchedule)
  FugSchedulerRuntime.normalizeScheduleArrays(persisted)
  local scheduleJson = FugSchedulerRuntime.encodeJson(persisted)
  if scheduleJson == "" then return nil, "schedule serialization failed" end
  return scheduleJson, nil
end

-- Save the active configuration into the ten-entry persistent catalogue.
function FugSchedulerRuntime.requestSaveBackup()
  if not FugSchedulerRuntime.ensureBackupCatalogueLoaded() then return false end
  local name = string.match(Controls.ConfigurationBackupName and Controls.ConfigurationBackupName.String or "", "^%s*(.-)%s*$") or ""
  if name == "" then
    FugSchedulerRuntime.refreshBackupControls("Save rejected: enter a configuration name")
    return false
  end
  for _, item in ipairs(FugSchedulerRuntime.backupCatalog.configurations) do
    if item.name == name then
      FugSchedulerRuntime.pendingBackupAction = {type = "overwrite", id = item.id, name = name}
      FugSchedulerRuntime.selectedBackupId = item.id
      FugSchedulerRuntime.refreshBackupControls("Overwrite " .. name .. "? Press Confirm or Cancel.")
      return true
    end
  end
  if #FugSchedulerRuntime.backupCatalog.configurations >= FugSchedulerRuntime.backupCatalogueMaximum then
    FugSchedulerRuntime.refreshBackupControls("Save rejected: maximum of 10 Saved Configurations reached")
    return false
  end
  local scheduleJson, scheduleError = FugSchedulerRuntime.activeScheduleJson()
  if not scheduleJson then
    FugSchedulerRuntime.refreshBackupControls("Save failed: " .. tostring(scheduleError))
    return false
  end
  local existingIds = {}
  for _, item in ipairs(FugSchedulerRuntime.backupCatalog.configurations) do existingIds[item.id] = true end
  local item = {
    id = FugSchedulerRuntime.generateUuid(existingIds),
    name = name,
    savedAt = os.date("%Y-%m-%dT%H:%M:%S"),
    scheduleJson = scheduleJson
  }
  table.insert(FugSchedulerRuntime.backupCatalog.configurations, item)
  FugSchedulerRuntime.selectedBackupId = item.id
  return FugSchedulerRuntime.persistControlBackupCatalogue(
    FugSchedulerRuntime.backupCatalog,
    "Saved configuration " .. name
  )
end

-- Arm a load without parsing the selected schedule; confirmation performs the parse and validation.
function FugSchedulerRuntime.requestLoadBackup()
  if not FugSchedulerRuntime.ensureBackupCatalogueLoaded() then return false end
  local entry = FugSchedulerRuntime.backupById(FugSchedulerRuntime.selectedBackupId)
  if not entry then
    FugSchedulerRuntime.refreshBackupControls("Load rejected: select a Saved Configuration")
    return false
  end
  FugSchedulerRuntime.pendingBackupAction = {type = "load", id = entry.id, name = entry.name}
  FugSchedulerRuntime.refreshBackupControls("Load " .. entry.name .. "? Turn Master Enable off, then press Confirm.")
  return true
end

-- Arm deletion of one control-backed Saved Configuration.
function FugSchedulerRuntime.requestDeleteBackup()
  if not FugSchedulerRuntime.ensureBackupCatalogueLoaded() then return false end
  local entry = FugSchedulerRuntime.backupById(FugSchedulerRuntime.selectedBackupId)
  if not entry then
    FugSchedulerRuntime.refreshBackupControls("Delete rejected: select a Saved Configuration")
    return false
  end
  FugSchedulerRuntime.pendingBackupAction = {type = "delete", id = entry.id, name = entry.name}
  FugSchedulerRuntime.refreshBackupControls("Delete " .. entry.name .. "? Press Confirm or Cancel.")
  return true
end

-- Validate one complete portable backup envelope and its contained schedule.
function FugSchedulerRuntime.validateBackupEnvelope(candidate)
  if type(candidate) ~= "table" or candidate.schemaVersion ~= 1 then
    return nil, "Backup schemaVersion must be 1"
  end
  local id = tostring(candidate.id or "")
  local name = string.match(tostring(candidate.name or ""), "^%s*(.-)%s*$") or ""
  if id == "" or name == "" then return nil, "Backup requires an ID and name" end
  local schedule, _, scheduleError = FugSchedulerRuntime.validateSchedule(candidate.schedule)
  if not schedule then return nil, tostring(scheduleError) end
  local envelope = {
    schemaVersion = 1,
    id = id,
    name = name,
    savedAt = tostring(candidate.savedAt or os.date("%Y-%m-%dT%H:%M:%S")),
    schedule = FugSchedulerRuntime.copyPersisted(schedule)
  }
  FugSchedulerRuntime.normalizeScheduleArrays(envelope.schedule)
  return envelope, nil
end

-- Parse and validate only the selected catalogue schedule.
function FugSchedulerRuntime.loadBackupEnvelope(entry)
  if not entry then return nil, "select a Saved Configuration" end
  local item = FugSchedulerRuntime.catalogueBackupById(entry.id)
  if not item then return nil, "Saved Configuration is no longer present" end
  local decodeOk, schedule, decodeError = pcall(FugSchedulerRuntime.json.decode, item.scheduleJson)
  if not decodeOk then return nil, tostring(schedule) end
  if schedule == nil then return nil, tostring(decodeError) end
  return FugSchedulerRuntime.validateBackupEnvelope({
    schemaVersion = 1,
    id = item.id,
    name = item.name,
    savedAt = item.savedAt,
    schedule = schedule
  })
end

-- Atomically install one validated backup with a new local revision while Master Enable is off.
function FugSchedulerRuntime.loadBackup(envelope)
  if FugSchedulerRuntime.automaticExecutionEnabled() then
    FugSchedulerRuntime.refreshBackupControls("Load rejected: turn Master Enable off before restoring configuration")
    return false
  end
  local candidate = FugSchedulerRuntime.copyPersisted(envelope.schedule)
  candidate.revision = (tonumber(FugSchedulerRuntime.activeSchedule and FugSchedulerRuntime.activeSchedule.revision) or 0) + 1
  local validated, warnings, validationError = FugSchedulerRuntime.validateSchedule(candidate)
  if not validated then
    FugSchedulerRuntime.refreshBackupControls("Load rejected: " .. tostring(validationError))
    return false
  end
  local persisted = FugSchedulerRuntime.copyPersisted(validated)
  FugSchedulerRuntime.normalizeScheduleArrays(persisted)
  local serialized = FugSchedulerRuntime.encodeJson(persisted)
  if serialized == "" then
    FugSchedulerRuntime.refreshBackupControls("Load failed: ScheduleData JSON serialization failed")
    return false
  end
  FugSchedulerRuntime.writingScheduleData = true
  local writeOk, writeError = pcall(function() Controls.ScheduleData.String = serialized end)
  FugSchedulerRuntime.writingScheduleData = false
  if not writeOk then
    FugSchedulerRuntime.refreshBackupControls("Load failed: ScheduleData write failed: " .. tostring(writeError))
    return false
  end
  local selectedId = FugSchedulerRuntime.selectedSchedulerId
  if not validated._schedulersById[selectedId] then selectedId = validated.schedulers[1].id end
  FugSchedulerRuntime.installValidatedSchedule(validated, warnings, selectedId, "Restored")
  FugSchedulerRuntime.refreshBackupControls("Loaded configuration " .. envelope.name .. " at revision " .. validated.revision)
  FugSchedulerRuntime.scheduleBackupFileRefresh("Backup files refreshed after configuration load")
  return true
end

-- Confirm an armed catalogue overwrite, selected load, or catalogue deletion.
function FugSchedulerRuntime.confirmBackupAction()
  local pending = FugSchedulerRuntime.pendingBackupAction
  if not pending then
    FugSchedulerRuntime.refreshBackupControls("Nothing is awaiting confirmation")
    return false
  end
  if not FugSchedulerRuntime.ensureBackupCatalogueLoaded() then return false end
  local item, itemIndex
  for index, candidate in ipairs(FugSchedulerRuntime.backupCatalog.configurations) do
    if candidate.id == pending.id then item, itemIndex = candidate, index break end
  end
  if not item then
    FugSchedulerRuntime.pendingBackupAction = nil
    FugSchedulerRuntime.refreshBackupControls("Confirmation cancelled: Saved Configuration no longer exists")
    return false
  end

  if pending.type == "overwrite" then
    local scheduleJson, scheduleError = FugSchedulerRuntime.activeScheduleJson()
    if not scheduleJson then
      FugSchedulerRuntime.refreshBackupControls("Overwrite failed: " .. tostring(scheduleError))
      return false
    end
    item.savedAt = os.date("%Y-%m-%dT%H:%M:%S")
    item.scheduleJson = scheduleJson
    FugSchedulerRuntime.pendingBackupAction = nil
    return FugSchedulerRuntime.persistControlBackupCatalogue(
      FugSchedulerRuntime.backupCatalog,
      "Overwrote configuration " .. item.name
    )
  elseif pending.type == "load" then
    local envelope, loadError = FugSchedulerRuntime.loadBackupEnvelope(FugSchedulerRuntime.backupById(item.id))
    if not envelope then
      FugSchedulerRuntime.refreshBackupControls("Load rejected: " .. tostring(loadError))
      return false
    end
    local loaded = FugSchedulerRuntime.loadBackup(envelope)
    if loaded then FugSchedulerRuntime.pendingBackupAction = nil end
    return loaded
  elseif pending.type == "delete" then
    table.remove(FugSchedulerRuntime.backupCatalog.configurations, itemIndex)
    FugSchedulerRuntime.pendingBackupAction = nil
    FugSchedulerRuntime.selectedBackupId = nil
    return FugSchedulerRuntime.persistControlBackupCatalogue(
      FugSchedulerRuntime.backupCatalog,
      "Deleted configuration " .. item.name
    )
  end

  FugSchedulerRuntime.pendingBackupAction = nil
  FugSchedulerRuntime.refreshBackupControls("Unknown confirmation action cancelled")
  return false
end

-- Cancel an armed catalogue action without changing persistent data.
function FugSchedulerRuntime.cancelBackupAction()
  FugSchedulerRuntime.pendingBackupAction = nil
  FugSchedulerRuntime.refreshBackupControls("Pending backup action cancelled")
end

-- Return portable envelope JSON while leaving the selected schedule string opaque.
function FugSchedulerRuntime.selectedBackupTransferJson()
  if not FugSchedulerRuntime.ensureBackupCatalogueLoaded() then return nil, "Saved Configurations are unavailable" end
  local item = FugSchedulerRuntime.catalogueBackupById(FugSchedulerRuntime.selectedBackupId)
  if not item then return nil, "select a Saved Configuration" end
  local metadata = FugSchedulerRuntime.encodeJson({
    schemaVersion = 1,
    id = item.id,
    name = item.name,
    savedAt = item.savedAt
  })
  if metadata == "" then return nil, "metadata serialization failed" end
  metadata = string.gsub(metadata, "}%s*$", "")
  return metadata .. ",\n  \"schedule\": " .. item.scheduleJson .. "\n}", nil
end

-- Copy the selected Saved Configuration into the JSON clipboard.
function FugSchedulerRuntime.exportSelectedBackup()
  local serialized, exportError = FugSchedulerRuntime.selectedBackupTransferJson()
  if not serialized then
    FugSchedulerRuntime.refreshBackupControls("Copy rejected: " .. tostring(exportError))
    return false
  end
  FugSchedulerRuntime.setText("ConfigurationBackupTransfer", serialized)
  FugSchedulerRuntime.refreshBackupControls("Exported selected Saved Configuration to the JSON clipboard")
  FugSchedulerRuntime.scheduleBackupFileRefresh("Backup files refreshed after configuration export")
  return true
end

-- Validate complete clipboard JSON before adding it to the catalogue; never change live ScheduleData.
function FugSchedulerRuntime.importBackupTransfer()
  if not FugSchedulerRuntime.ensureBackupCatalogueLoaded() then return false end
  local source = Controls.ConfigurationBackupTransfer and Controls.ConfigurationBackupTransfer.String or ""
  if source == "" then
    FugSchedulerRuntime.refreshBackupControls("Import rejected: paste backup JSON first")
    return false
  end
  local decodeOk, decoded, decodeError = pcall(FugSchedulerRuntime.json.decode, source)
  if not decodeOk then
    FugSchedulerRuntime.refreshBackupControls("Import rejected: " .. tostring(decoded))
    return false
  end
  if decoded == nil then
    FugSchedulerRuntime.refreshBackupControls("Import rejected: " .. tostring(decodeError))
    return false
  end
  local envelope, validationError = FugSchedulerRuntime.validateBackupEnvelope(decoded)
  if not envelope then
    FugSchedulerRuntime.refreshBackupControls("Import rejected: " .. tostring(validationError))
    return false
  end
  if #FugSchedulerRuntime.backupCatalog.configurations >= FugSchedulerRuntime.backupCatalogueMaximum then
    FugSchedulerRuntime.refreshBackupControls("Import rejected: maximum of 10 Saved Configurations reached")
    return false
  end
  local existingIds = {}
  for _, item in ipairs(FugSchedulerRuntime.backupCatalog.configurations) do
    existingIds[item.id] = true
    if item.name == envelope.name then
      FugSchedulerRuntime.refreshBackupControls("Import rejected: a Saved Configuration already uses that name")
      return false
    end
  end
  if existingIds[envelope.id] then envelope.id = FugSchedulerRuntime.generateUuid(existingIds) end
  local scheduleJson = FugSchedulerRuntime.encodeJson(envelope.schedule)
  if scheduleJson == "" then
    FugSchedulerRuntime.refreshBackupControls("Import rejected: validated schedule serialization failed")
    return false
  end
  table.insert(FugSchedulerRuntime.backupCatalog.configurations, {
    id = envelope.id,
    name = envelope.name,
    savedAt = os.date("%Y-%m-%dT%H:%M:%S"),
    scheduleJson = scheduleJson
  })
  FugSchedulerRuntime.selectedBackupId = envelope.id
  return FugSchedulerRuntime.persistControlBackupCatalogue(
    FugSchedulerRuntime.backupCatalog,
    "Imported from JSON as Saved Configuration " .. envelope.name
  )
end

-- Convert an operator configuration name to a readable, filesystem-safe filename label.
function FugSchedulerRuntime.backupFileLabel(name)
  local label = tostring(name or "")
  label = string.gsub(label, "[%c/\\:*?\"<>|]", " ")
  label = string.gsub(label, "%s+", " ")
  label = string.match(label, "^%s*(.-)%s*$") or ""
  label = string.gsub(label, "^%.+", "")
  label = string.gsub(label, "%.*$", "")
  label = string.sub(label, 1, 80)
  label = string.match(label, "^%s*(.-)%s*$") or ""
  return label ~= "" and label or "Configuration Backup"
end

-- Build one readable immutable filename such as "Build Backup 1 2026-11-11_140700.json".
function FugSchedulerRuntime.backupFileName(envelope)
  local savedAt = tostring(envelope.savedAt or "")
  local datePart, hour, minute, second = string.match(
    savedAt,
    "^(%d%d%d%d%-%d%d%-%d%d)T(%d%d):(%d%d):(%d%d)"
  )
  if not datePart then
    datePart, hour, minute, second = os.date("%Y-%m-%d"), os.date("%H"), os.date("%M"), os.date("%S")
  end
  return string.format(
    "%s %s_%s%s%s.json",
    FugSchedulerRuntime.backupFileLabel(envelope.name),
    datePart,
    hour,
    minute,
    second
  )
end

-- Return one listed physical backup file by filename ID.
function FugSchedulerRuntime.backupFileById(id)
  for _, entry in ipairs(FugSchedulerRuntime.backupFileEntries or {}) do
    if entry.id == id then return entry end
  end
  return nil
end

-- Refresh physical file controls after a filename-only scan or selection change.
function FugSchedulerRuntime.refreshBackupFileControls(message)
  local choices = {}
  for _, entry in ipairs(FugSchedulerRuntime.backupFileEntries or {}) do
    table.insert(choices, {Text = entry.fileName, Id = entry.id})
  end
  if Controls.ConfigurationBackupFileSelect then
    Controls.ConfigurationBackupFileSelect.Choices = choices
    local selected = FugSchedulerRuntime.backupFileById(FugSchedulerRuntime.selectedBackupFileId) or
      FugSchedulerRuntime.backupFileEntries[1]
    FugSchedulerRuntime.selectedBackupFileId = selected and selected.id or nil
    Controls.ConfigurationBackupFileSelect.String = selected and
      FugSchedulerRuntime.encodeChoice(selected.fileName, selected.id) or ""
  end
  local unavailable = System and System.IsEmulating
  if Controls.RefreshConfigurationBackupFiles then Controls.RefreshConfigurationBackupFiles.IsDisabled = unavailable end
  if Controls.ImportConfigurationBackupFile then
    Controls.ImportConfigurationBackupFile.IsDisabled = unavailable or FugSchedulerRuntime.selectedBackupFileId == nil
  end
  if Controls.SaveConfigurationBackupFile then
    Controls.SaveConfigurationBackupFile.IsDisabled = unavailable or FugSchedulerRuntime.backupById(FugSchedulerRuntime.selectedBackupId) == nil
  end
  FugSchedulerRuntime.setText(
    "ConfigurationBackupFileStatus",
    message or (unavailable and "Backup files are unavailable in Designer Emulator." or string.format(
      "%d backup file%s listed",
      #(FugSchedulerRuntime.backupFileEntries or {}),
      #(FugSchedulerRuntime.backupFileEntries or {}) == 1 and "" or "s"
    ))
  )
end

-- Refresh the physical backup-file list by filename only; no file is opened.
function FugSchedulerRuntime.refreshBackupFileList(message)
  if System and System.IsEmulating then
    FugSchedulerRuntime.backupFileEntries = {}
    FugSchedulerRuntime.selectedBackupFileId = nil
    FugSchedulerRuntime.refreshBackupFileControls("Backup files are unavailable in Designer Emulator.")
    return false
  end
  local listOk, listing = pcall(dir.get, FugSchedulerRuntime.backupDirectoryPath)
  if not listOk then
    FugSchedulerRuntime.refreshBackupFileControls("File refresh failed: " .. tostring(listing))
    return false
  end
  local entries = {}
  for _, fileEntry in ipairs(listing or {}) do
    if fileEntry.type == "file" and string.match(string.lower(fileEntry.name or ""), "%.json$") then
      table.insert(entries, {id = fileEntry.name, fileName = fileEntry.name})
    end
  end
  table.sort(entries, function(a, b) return a.fileName < b.fileName end)
  FugSchedulerRuntime.backupFileEntries = entries
  if not FugSchedulerRuntime.backupFileById(FugSchedulerRuntime.selectedBackupFileId) then
    FugSchedulerRuntime.selectedBackupFileId = entries[1] and entries[1].id or nil
  end
  FugSchedulerRuntime.refreshBackupFileControls(message)
  return true
end

-- Ensure the physical backup directory exists before writing a new file.
function FugSchedulerRuntime.ensureBackupDirectory()
  local ok, result = pcall(function()
    if dir.get(FugSchedulerRuntime.backupRootPath) == nil then dir.create(FugSchedulerRuntime.backupRootPath) end
    if dir.get(FugSchedulerRuntime.backupDirectoryPath) == nil then dir.create(FugSchedulerRuntime.backupDirectoryPath) end
    if dir.get(FugSchedulerRuntime.backupDirectoryPath) == nil then
      error("could not create " .. FugSchedulerRuntime.backupDirectoryPath)
    end
  end)
  return ok, result
end

-- Read one selected physical JSON file without touching any other listed file.
function FugSchedulerRuntime.readBackupFile(entry)
  local path = FugSchedulerRuntime.backupDirectoryPath .. "/" .. tostring(entry and entry.fileName or "")
  local loadOk, value = pcall(FugSchedulerRuntime.json.load, path)
  if not loadOk then return nil, tostring(value) end
  if type(value) == "string" then
    local decodeOk, decoded, decodeError = pcall(FugSchedulerRuntime.json.decode, value)
    if not decodeOk then return nil, tostring(decoded) end
    if decoded == nil then return nil, tostring(decodeError) end
    value = decoded
  end
  if type(value) ~= "table" then return nil, "backup file did not contain a JSON object" end
  return value, nil
end

-- Export the selected catalogue backup as a new immutable physical file.
function FugSchedulerRuntime.saveSelectedBackupFile()
  if System and System.IsEmulating then
    FugSchedulerRuntime.refreshBackupFileControls("Configuration file export is unavailable in Designer Emulator.")
    return false
  end
  if not FugSchedulerRuntime.ensureBackupCatalogueLoaded() then return false end
  local entry = FugSchedulerRuntime.backupById(FugSchedulerRuntime.selectedBackupId)
  local envelope, envelopeError = FugSchedulerRuntime.loadBackupEnvelope(entry)
  if not envelope then
    FugSchedulerRuntime.refreshBackupFileControls("File export rejected: " .. tostring(envelopeError))
    return false
  end
  envelope.id = FugSchedulerRuntime.generateUuid({})
  envelope.savedAt = os.date("%Y-%m-%dT%H:%M:%S")
  local directoryOk, directoryError = FugSchedulerRuntime.ensureBackupDirectory()
  if not directoryOk then
    FugSchedulerRuntime.refreshBackupFileControls("File export failed: " .. tostring(directoryError))
    return false
  end
  local fileName = FugSchedulerRuntime.backupFileName(envelope)
  local listOk, listing = pcall(dir.get, FugSchedulerRuntime.backupDirectoryPath)
  if not listOk then
    FugSchedulerRuntime.refreshBackupFileControls("File export failed: " .. tostring(listing))
    return false
  end
  for _, existing in ipairs(listing or {}) do
    if existing.type == "file" and existing.name == fileName then
      FugSchedulerRuntime.refreshBackupFileControls("File already exists; no replacement was attempted")
      return false
    end
  end
  local writeOk, writeError = pcall(
    FugSchedulerRuntime.json.dump,
    envelope,
    FugSchedulerRuntime.backupDirectoryPath .. "/" .. fileName
  )
  if not writeOk then
    FugSchedulerRuntime.refreshBackupFileControls("File export failed: " .. tostring(writeError))
    return false
  end
  FugSchedulerRuntime.refreshBackupFileList("Exported selected configuration to " .. fileName)
  return true
end

-- Validate the selected physical file, import it into the catalogue, and arm confirmed loading.
function FugSchedulerRuntime.importSelectedBackupFile()
  if System and System.IsEmulating then
    FugSchedulerRuntime.refreshBackupFileControls("Importing backup files is unavailable in Designer Emulator.")
    return false
  end
  local entry = FugSchedulerRuntime.backupFileById(FugSchedulerRuntime.selectedBackupFileId)
  if not entry then
    FugSchedulerRuntime.refreshBackupFileControls("Select a backup file")
    return false
  end
  local candidate, readError = FugSchedulerRuntime.readBackupFile(entry)
  if not candidate then
    FugSchedulerRuntime.refreshBackupFileControls("File import rejected: " .. tostring(readError))
    return false
  end
  local envelope, validationError = FugSchedulerRuntime.validateBackupEnvelope(candidate)
  if not envelope then
    FugSchedulerRuntime.refreshBackupFileControls(
      "File import rejected; catalogue and live configuration unchanged: " .. tostring(validationError)
    )
    return false
  end
  if not FugSchedulerRuntime.ensureBackupCatalogueLoaded() then return false end
  if #FugSchedulerRuntime.backupCatalog.configurations >= FugSchedulerRuntime.backupCatalogueMaximum then
    FugSchedulerRuntime.refreshBackupFileControls("File import rejected: maximum of 10 Saved Configurations reached")
    return false
  end
  local existingIds = {}
  for _, item in ipairs(FugSchedulerRuntime.backupCatalog.configurations) do
    existingIds[item.id] = true
    if item.name == envelope.name then
      FugSchedulerRuntime.refreshBackupFileControls(
        "File import rejected: a Saved Configuration already uses that name"
      )
      return false
    end
  end
  if existingIds[envelope.id] then envelope.id = FugSchedulerRuntime.generateUuid(existingIds) end
  local scheduleJson = FugSchedulerRuntime.encodeJson(envelope.schedule)
  if scheduleJson == "" then
    FugSchedulerRuntime.refreshBackupFileControls("File import rejected: validated schedule serialization failed")
    return false
  end
  local previousSelection = FugSchedulerRuntime.selectedBackupId
  table.insert(FugSchedulerRuntime.backupCatalog.configurations, {
    id = envelope.id,
    name = envelope.name,
    savedAt = os.date("%Y-%m-%dT%H:%M:%S"),
    scheduleJson = scheduleJson
  })
  FugSchedulerRuntime.selectedBackupId = envelope.id
  if not FugSchedulerRuntime.persistControlBackupCatalogue(
      FugSchedulerRuntime.backupCatalog,
      "Imported file as Saved Configuration " .. envelope.name
    ) then
    table.remove(FugSchedulerRuntime.backupCatalog.configurations)
    FugSchedulerRuntime.selectedBackupId = previousSelection
    FugSchedulerRuntime.rebuildBackupEntries()
    return false
  end
  FugSchedulerRuntime.pendingBackupAction = {type = "load", id = envelope.id, name = envelope.name}
  FugSchedulerRuntime.refreshBackupControls(
    "Imported " .. envelope.name .. "; turn Master Enable off, then press Confirm to load it"
  )
  FugSchedulerRuntime.refreshBackupFileControls(
    "Imported " .. entry.fileName .. " into Saved Configurations and armed confirmed loading"
  )
  return true
end

-- Populate persistent presentation and logging preferences without touching schedule configuration.
function FugSchedulerRuntime.refreshPreferences(message)
  FugSchedulerRuntime.updatingPreferences = true

  local dateLabels = {DMY = "dd/mm/yyyy", MDY = "mm/dd/yyyy", ISO = "yyyy-mm-dd"}
  if Controls.DateFormatPreference then
    Controls.DateFormatPreference.Choices = {
      {Text = dateLabels.DMY, Id = "DMY"},
      {Text = dateLabels.MDY, Id = "MDY"},
      {Text = dateLabels.ISO, Id = "ISO"}
    }
    local format = FugSchedulerRuntime.dateFormatPreference()
    Controls.DateFormatPreference.String = FugSchedulerRuntime.encodeChoice(dateLabels[format], format)
  end

  local logChoices = {
    {Text = LogLevelLabels[LogLevel.DEBUG], Id = LogLevel.DEBUG},
    {Text = LogLevelLabels[LogLevel.INFO], Id = LogLevel.INFO},
    {Text = LogLevelLabels[LogLevel.ERROR], Id = LogLevel.ERROR},
    {Text = LogLevelLabels[LogLevel.OFF], Id = LogLevel.OFF}
  }
  local tolerance = FugSchedulerRuntime.oneShotToleranceSeconds()
  if Controls.OneShotLateToleranceSeconds then
    Controls.OneShotLateToleranceSeconds.Value = tolerance
  end

  local debugLevel = FugSchedulerRuntime.loggingLevel("DebugLogLevel", LogLevel.INFO)
  local eventLevel = FugSchedulerRuntime.loggingLevel("EventLogLevel", LogLevel.OFF)
  if Controls.DebugLogLevel then
    Controls.DebugLogLevel.Choices = logChoices
    Controls.DebugLogLevel.String = FugSchedulerRuntime.encodeChoice(LogLevelLabels[debugLevel], debugLevel)
  end
  if Controls.EventLogLevel then
    Controls.EventLogLevel.Choices = logChoices
    Controls.EventLogLevel.String = FugSchedulerRuntime.encodeChoice(LogLevelLabels[eventLevel], eventLevel)
  end

  FugSchedulerRuntime.updatingPreferences = false
  local format = FugSchedulerRuntime.dateFormatPreference()
  FugSchedulerRuntime.setText(
    "PreferencesStatus",
    message or string.format(
      "Date format: %s | One-shot tolerance: %d seconds | Debug Output: %s | Event Log: %s",
      dateLabels[format],
      tolerance,
      LogLevelLabels[debugLevel],
      LogLevelLabels[eventLevel]
    )
  )
end

-- Attach handlers for Action loading, Schedule loading, and deterministic resolution tests.
function FugSchedulerRuntime.attachHandlers()
  if Controls.ActionSource then
    Controls.ActionSource.EventHandler = function() FugSchedulerRuntime.reloadActions() end
  end

  if Controls.AutomaticExecutionEnabled then
    Controls.AutomaticExecutionEnabled.EventHandler = function(control)
      if FugSchedulerRuntime.updatingExecutionControl then return end
      if control.Boolean then
        FugSchedulerRuntime.clearDiagnosticTestTime("Master Enable turned on", true)
        FugSchedulerRuntime.setExecutionMessage("Master Enable is on; Scheduler initialising live state.")
      else
        FugSchedulerRuntime.setExecutionMessage("Master Enable is off; callbacks and repeats are blocked")
        for _, plan in pairs(FugSchedulerRuntime.runtimePlans) do FugSchedulerRuntime.clearRepeats(plan) end
      end
      FugSchedulerRuntime.refreshStatus()
      FugSchedulerRuntime.resolveSelectedTime()
    end
  end

  if Controls.ScheduleData then
    Controls.ScheduleData.EventHandler = function()
      if not FugSchedulerRuntime.writingScheduleData then
        FugSchedulerRuntime.overrideDateBuffer = nil
        FugSchedulerRuntime.reloadSchedule()
      end
    end
  end

  if Controls.SchedulerDefinitionSelect then
    Controls.SchedulerDefinitionSelect.EventHandler = function(control)
      FugSchedulerRuntime.selectedSchedulerId = FugSchedulerRuntime.choiceId(control.String)
      FugSchedulerRuntime.refreshSelectedSchedulerViews()
    end
  end
  if Controls.InspectorSlotSelect then
    Controls.InspectorSlotSelect.EventHandler = function(control)
      FugSchedulerRuntime.selectedSlotNumber = tonumber(FugSchedulerRuntime.choiceId(control.String)) or 1
      FugSchedulerRuntime.refreshInspector()
    end
  end
  if Controls.SchedulerSlotsPreviousBank then
    Controls.SchedulerSlotsPreviousBank.EventHandler = function(control)
      if not control.Boolean then return end
      FugSchedulerRuntime.slotBank = math.max(1, (FugSchedulerRuntime.slotBank or 1) - 1)
      FugSchedulerRuntime.refreshSlotControls()
    end
  end
  if Controls.SchedulerSlotsNextBank then
    Controls.SchedulerSlotsNextBank.EventHandler = function(control)
      if not control.Boolean then return end
      FugSchedulerRuntime.slotBank = (FugSchedulerRuntime.slotBank or 1) + 1
      FugSchedulerRuntime.refreshSlotControls()
    end
  end

  for slotNumber = 1, FugSchedulerRuntime.slotCount() do
    local capturedSlotNumber = slotNumber
    local definitionControl = countedControl("SchedulerSlotDefinition", capturedSlotNumber)
    if definitionControl then
      definitionControl.EventHandler = function(control)
        if FugSchedulerRuntime.updatingSlotControls then return end
        FugSchedulerRuntime.assignSlot(capturedSlotNumber, FugSchedulerRuntime.choiceId(control.String))
      end
    end
    local enabledControl = countedControl("SchedulerSlotEnabled", capturedSlotNumber)
    if enabledControl then
      enabledControl.EventHandler = function(control)
        if FugSchedulerRuntime.updatingSlotControls then return end
        FugSchedulerRuntime.setSlotState(capturedSlotNumber, "enabled", control.Boolean)
      end
    end
    local pausedControl = countedControl("SchedulerSlotPaused", capturedSlotNumber)
    if pausedControl then
      pausedControl.EventHandler = function(control)
        if FugSchedulerRuntime.updatingSlotControls then return end
        FugSchedulerRuntime.setSlotPaused(capturedSlotNumber, control.Boolean)
      end
    end
    local advanceControl = countedControl("SchedulerSlotAdvance", capturedSlotNumber)
    if advanceControl then
      advanceControl.EventHandler = function(control)
        if control.Boolean then FugSchedulerRuntime.advanceSlotToNextEvent(capturedSlotNumber) end
      end
    end
    local restoreControl = countedControl("SchedulerSlotRestoreSchedule", capturedSlotNumber)
    if restoreControl then
      restoreControl.EventHandler = function(control)
        if control.Boolean then FugSchedulerRuntime.restoreSlotScheduleState(capturedSlotNumber) end
      end
    end
    local pauseModeControl = countedControl("SchedulerSlotPauseMode", capturedSlotNumber)
    if pauseModeControl then
      pauseModeControl.EventHandler = function(control)
        if FugSchedulerRuntime.updatingSlotControls then return end
        FugSchedulerRuntime.setSlotPauseConfiguration(
          capturedSlotNumber,
          "pauseMode",
          FugSchedulerRuntime.choiceId(control.String)
        )
      end
    end
    local pauseDurationControl = countedControl("SchedulerSlotPauseDurationMinutes", capturedSlotNumber)
    if pauseDurationControl then
      pauseDurationControl.EventHandler = function(control)
        if FugSchedulerRuntime.updatingSlotControls then return end
        FugSchedulerRuntime.setSlotPauseConfiguration(capturedSlotNumber, "pauseDurationMinutes", control.String)
      end
    end
    local pauseUntilControl = countedControl("SchedulerSlotPauseUntilTime", capturedSlotNumber)
    if pauseUntilControl then
      pauseUntilControl.EventHandler = function(control)
        if FugSchedulerRuntime.updatingSlotControls then return end
        FugSchedulerRuntime.setSlotPauseConfiguration(capturedSlotNumber, "pauseUntilTime", control.String)
      end
    end
  end

  if Controls.InspectorSlotEnabled then
    Controls.InspectorSlotEnabled.EventHandler = function(control)
      if FugSchedulerRuntime.updatingInspectorControls then return end
      FugSchedulerRuntime.setSlotState(FugSchedulerRuntime.selectedSlotNumber, "enabled", control.Boolean)
    end
  end
  if Controls.InspectorSlotPaused then
    Controls.InspectorSlotPaused.EventHandler = function(control)
      if FugSchedulerRuntime.updatingInspectorControls then return end
      FugSchedulerRuntime.setSlotPaused(FugSchedulerRuntime.selectedSlotNumber, control.Boolean)
    end
  end
  if Controls.InspectorPauseMode then
    Controls.InspectorPauseMode.EventHandler = function(control)
      if FugSchedulerRuntime.updatingInspectorControls then return end
      FugSchedulerRuntime.setSlotPauseConfiguration(
        FugSchedulerRuntime.selectedSlotNumber,
        "pauseMode",
        FugSchedulerRuntime.choiceId(control.String)
      )
    end
  end
  if Controls.InspectorPauseDurationMinutes then
    Controls.InspectorPauseDurationMinutes.EventHandler = function(control)
      if FugSchedulerRuntime.updatingInspectorControls then return end
      FugSchedulerRuntime.setSlotPauseConfiguration(
        FugSchedulerRuntime.selectedSlotNumber,
        "pauseDurationMinutes",
        control.String
      )
    end
  end
  if Controls.InspectorPauseUntilTime then
    Controls.InspectorPauseUntilTime.EventHandler = function(control)
      if FugSchedulerRuntime.updatingInspectorControls then return end
      FugSchedulerRuntime.setSlotPauseConfiguration(
        FugSchedulerRuntime.selectedSlotNumber,
        "pauseUntilTime",
        control.String
      )
    end
  end
  if Controls.InspectorAdvanceNextEvent then
    Controls.InspectorAdvanceNextEvent.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.advanceSlotToNextEvent(FugSchedulerRuntime.selectedSlotNumber) end
    end
  end
  if Controls.InspectorRestoreSchedule then
    Controls.InspectorRestoreSchedule.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.restoreSlotScheduleState(FugSchedulerRuntime.selectedSlotNumber) end
    end
  end

  if Controls.SchedulerDefinitionLabel then
    Controls.SchedulerDefinitionLabel.EventHandler = function(control)
      if FugSchedulerRuntime.updatingSchedulerEditor then return end
      local label = control.String or ""
      FugSchedulerRuntime.commitScheduleEdit("Scheduler Definition label updated", function(candidate)
        local index = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
        if not index then return false, "selected Scheduler Definition no longer exists" end
        candidate.schedulers[index].label = label
      end)
    end
  end
  if Controls.SchedulerDefinitionDefaultWeekPattern then
    Controls.SchedulerDefinitionDefaultWeekPattern.EventHandler = function(control)
      if FugSchedulerRuntime.updatingSchedulerEditor then return end
      local weekPatternId = FugSchedulerRuntime.choiceId(control.String) or ""
      FugSchedulerRuntime.commitScheduleEdit("Default Week Pattern updated", function(candidate)
        local index = FugSchedulerRuntime.selectedSchedulerIndex(candidate)
        if not index then return false, "selected Scheduler Definition no longer exists" end
        candidate.schedulers[index].defaultWeekPatternId = weekPatternId
      end)
    end
  end
  if Controls.UnassignSchedulerDefinition then
    Controls.UnassignSchedulerDefinition.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.unassignSelectedDefinition() end
    end
  end
  if Controls.AddSchedulerDefinition then
    Controls.AddSchedulerDefinition.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.addScheduler() end
    end
  end
  if Controls.DuplicateSchedulerDefinition then
    Controls.DuplicateSchedulerDefinition.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.duplicateScheduler() end
    end
  end
  if Controls.DeleteSchedulerDefinition then
    Controls.DeleteSchedulerDefinition.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.deleteScheduler() end
    end
  end

  if Controls.DayPatternSelect then
    Controls.DayPatternSelect.EventHandler = function(control)
      if FugSchedulerRuntime.updatingDayPatternEditor then return end
      local scheduler = FugSchedulerRuntime.selectedScheduler()
      if not scheduler then return end
      FugSchedulerRuntime.selectedDayPatternIds[scheduler.id] = FugSchedulerRuntime.choiceId(control.String)
      FugSchedulerRuntime.selectedEventIds[scheduler.id] = nil
      FugSchedulerRuntime.refreshDayPatternEditor("Day Pattern selected")
    end
  end

  if Controls.DayPatternLabel then
    Controls.DayPatternLabel.EventHandler = function(control)
      if FugSchedulerRuntime.updatingDayPatternEditor then return end
      local label = control.String or ""
      FugSchedulerRuntime.commitScheduleEdit("Day Pattern label updated", function(candidate)
        local _, dayPattern = FugSchedulerRuntime.candidateSelectedDayPattern(candidate)
        if not dayPattern then return false, "selected Day Pattern no longer exists" end
        dayPattern.label = label
      end, nil, "DayPatternEditorStatus")
    end
  end

  if Controls.AddDayPattern then
    Controls.AddDayPattern.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.addDayPattern() end
    end
  end

  if Controls.DuplicateDayPattern then
    Controls.DuplicateDayPattern.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.duplicateDayPattern() end
    end
  end

  if Controls.DeleteDayPattern then
    Controls.DeleteDayPattern.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.deleteDayPattern() end
    end
  end

  if Controls.EventSelect then
    Controls.EventSelect.EventHandler = function(control)
      if FugSchedulerRuntime.updatingDayPatternEditor then return end
      local scheduler = FugSchedulerRuntime.selectedScheduler()
      if not scheduler then return end
      FugSchedulerRuntime.selectedEventIds[scheduler.id] = FugSchedulerRuntime.choiceId(control.String)
      FugSchedulerRuntime.refreshDayPatternEditor("Event selected")
    end
  end

  if Controls.EventLabel then
    Controls.EventLabel.EventHandler = function(control)
      if FugSchedulerRuntime.updatingDayPatternEditor then return end
      local label = control.String or ""
      FugSchedulerRuntime.commitScheduleEdit("Event label updated", function(candidate)
        local _, _, event = FugSchedulerRuntime.candidateSelectedEvent(candidate)
        if not event then return false, "selected Event no longer exists" end
        event.label = label
      end, nil, "DayPatternEditorStatus")
    end
  end

  if Controls.EventTime then
    Controls.EventTime.EventHandler = function(control)
      if FugSchedulerRuntime.updatingDayPatternEditor then return end
      local timeText = control.String or ""
      FugSchedulerRuntime.commitScheduleEdit("Event time updated", function(candidate)
        local _, _, event = FugSchedulerRuntime.candidateSelectedEvent(candidate)
        if not event then return false, "selected Event no longer exists" end
        event.time = timeText
      end, nil, "DayPatternEditorStatus")
    end
  end

  if Controls.AddEvent then
    Controls.AddEvent.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.addEvent() end
    end
  end

  if Controls.DuplicateEvent then
    Controls.DuplicateEvent.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.duplicateEvent() end
    end
  end

  if Controls.DeleteEvent then
    Controls.DeleteEvent.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.deleteEvent() end
    end
  end

  if Controls.EventActionSelect then
    Controls.EventActionSelect.EventHandler = function(control)
      if FugSchedulerRuntime.updatingDayPatternEditor then return end
      local scheduler, _, event = FugSchedulerRuntime.selectedEvent()
      if not event then return end
      local key = FugSchedulerRuntime.eventActionSelectionKey(scheduler, event)
      FugSchedulerRuntime.selectedEventActionIndexes[key] = tonumber(FugSchedulerRuntime.choiceId(control.String))
      FugSchedulerRuntime.refreshDayPatternEditor("Event Action selected")
    end
  end

  if Controls.EventActionPicker then
    Controls.EventActionPicker.EventHandler = function(control)
      if FugSchedulerRuntime.updatingDayPatternEditor then return end
      local actionId = FugSchedulerRuntime.choiceId(control.String)
      if not FugSchedulerRuntime.actionsById[actionId] then
        FugSchedulerRuntime.refreshDayPatternEditor("Attached Action update rejected: select a registered Action")
        return
      end
      FugSchedulerRuntime.updateSelectedEventAction("Attached Action updated", function(eventAction)
        eventAction.actionId = actionId
      end)
    end
  end

  if Controls.EventActionEnabled then
    Controls.EventActionEnabled.EventHandler = function(control)
      if FugSchedulerRuntime.updatingDayPatternEditor then return end
      local enabled = control.Boolean
      FugSchedulerRuntime.updateSelectedEventAction("Event Action enabled state updated", function(eventAction)
        eventAction.enabled = enabled
      end)
    end
  end

  if Controls.EventActionMode then
    Controls.EventActionMode.EventHandler = function(control)
      if FugSchedulerRuntime.updatingDayPatternEditor then return end
      local mode = FugSchedulerRuntime.choiceId(control.String)
      FugSchedulerRuntime.updateSelectedEventAction("Event Action mode updated", function(eventAction)
        if mode == "OneShot" then
          eventAction.oneShot = true
          eventAction.fireOnStartup = false
          eventAction.fireOnResume = false
          eventAction.repeatSeconds = nil
        elseif mode == "Stateful" then
          eventAction.oneShot = false
        else
          return false, "Event Action mode must be Stateful or One Shot"
        end
      end)
    end
  end

  if Controls.EventActionFireOnStartup then
    Controls.EventActionFireOnStartup.EventHandler = function(control)
      if FugSchedulerRuntime.updatingDayPatternEditor then return end
      local enabled = control.Boolean
      FugSchedulerRuntime.updateSelectedEventAction("Startup restore option updated", function(eventAction)
        if eventAction.oneShot then return false, "one-shot Event Actions cannot restore on startup" end
        eventAction.fireOnStartup = enabled
      end)
    end
  end

  if Controls.EventActionFireOnResume then
    Controls.EventActionFireOnResume.EventHandler = function(control)
      if FugSchedulerRuntime.updatingDayPatternEditor then return end
      local enabled = control.Boolean
      FugSchedulerRuntime.updateSelectedEventAction("Resume restore option updated", function(eventAction)
        if eventAction.oneShot then return false, "one-shot Event Actions cannot restore on resume" end
        eventAction.fireOnResume = enabled
      end)
    end
  end

  if Controls.EventActionRepeatSeconds then
    Controls.EventActionRepeatSeconds.EventHandler = function(control)
      if FugSchedulerRuntime.updatingDayPatternEditor then return end
      local text = string.match(control.String or "", "^%s*(.-)%s*$") or ""
      FugSchedulerRuntime.updateSelectedEventAction("Repeat interval updated", function(eventAction)
        if eventAction.oneShot and text ~= "" then return false, "one-shot Event Actions cannot repeat" end
        if text == "" then
          eventAction.repeatSeconds = nil
          return
        end
        local seconds = tonumber(text)
        if not seconds or seconds <= 0 or seconds % 1 ~= 0 then
          return false, "repeat interval must be a positive whole number of seconds"
        end
        eventAction.repeatSeconds = seconds
      end)
    end
  end

  if Controls.AddEventAction then
    Controls.AddEventAction.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.addEventAction() end
    end
  end

  if Controls.DeleteEventAction then
    Controls.DeleteEventAction.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.deleteEventAction() end
    end
  end

  if Controls.MoveEventActionUp then
    Controls.MoveEventActionUp.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.moveEventAction(-1) end
    end
  end

  if Controls.MoveEventActionDown then
    Controls.MoveEventActionDown.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.moveEventAction(1) end
    end
  end

  if Controls.WeekPatternSelect then
    Controls.WeekPatternSelect.EventHandler = function(control)
      if FugSchedulerRuntime.updatingWeekPatternEditor then return end
      local scheduler = FugSchedulerRuntime.selectedScheduler()
      if not scheduler then return end
      FugSchedulerRuntime.selectedWeekPatternIds[scheduler.id] = FugSchedulerRuntime.choiceId(control.String)
      FugSchedulerRuntime.refreshWeekPatternEditor("Week Pattern selected")
    end
  end

  if Controls.WeekPatternLabel then
    Controls.WeekPatternLabel.EventHandler = function(control)
      if FugSchedulerRuntime.updatingWeekPatternEditor then return end
      local label = control.String or ""
      FugSchedulerRuntime.commitScheduleEdit("Week Pattern label updated", function(candidate)
        local _, weekPattern = FugSchedulerRuntime.candidateSelectedWeekPattern(candidate)
        if not weekPattern then return false, "selected Week Pattern no longer exists" end
        weekPattern.label = label
      end, nil, "WeekPatternEditorStatus")
    end
  end

  for _, weekday in ipairs(FugSchedulerWeekdays) do
    local weekdayKey = weekday.key
    local controlName = weekday.controlName
    if Controls[controlName] then
      Controls[controlName].EventHandler = function(control)
        if FugSchedulerRuntime.updatingWeekPatternEditor then return end
        local dayPatternId = FugSchedulerRuntime.choiceId(control.String) or ""
        FugSchedulerRuntime.commitScheduleEdit(weekdayKey .. " assignment updated", function(candidate)
          local scheduler, weekPattern = FugSchedulerRuntime.candidateSelectedWeekPattern(candidate)
          if not weekPattern then return false, "selected Week Pattern no longer exists" end
          local dayPatternExists = false
          for _, dayPattern in ipairs(scheduler.dayPatterns) do
            if dayPattern.id == dayPatternId then dayPatternExists = true break end
          end
          if not dayPatternExists then return false, "selected Day Pattern no longer exists" end
          weekPattern.days[weekdayKey] = dayPatternId
        end, nil, "WeekPatternEditorStatus")
      end
    end
  end

  if Controls.AddWeekPattern then
    Controls.AddWeekPattern.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.addWeekPattern() end
    end
  end

  if Controls.DuplicateWeekPattern then
    Controls.DuplicateWeekPattern.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.duplicateWeekPattern() end
    end
  end

  if Controls.DeleteWeekPattern then
    Controls.DeleteWeekPattern.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.deleteWeekPattern() end
    end
  end

  if Controls.OverrideSelect then
    Controls.OverrideSelect.EventHandler = function(control)
      if FugSchedulerRuntime.updatingOverrideEditor then return end
      local scheduler = FugSchedulerRuntime.selectedScheduler()
      if not scheduler then return end
      FugSchedulerRuntime.selectedOverrideIds[scheduler.id] = FugSchedulerRuntime.choiceId(control.String)
      FugSchedulerRuntime.overrideDateBuffer = nil
      FugSchedulerRuntime.refreshOverrideEditor("Override selected")
    end
  end

  if Controls.OverrideLabel then
    Controls.OverrideLabel.EventHandler = function(control)
      if FugSchedulerRuntime.updatingOverrideEditor then return end
      local label = control.String or ""
      FugSchedulerRuntime.commitScheduleEdit("Override label updated", function(candidate)
        local _, override = FugSchedulerRuntime.candidateSelectedOverride(candidate)
        if not override then return false, "selected Override no longer exists" end
        override.label = label
      end, nil, "OverrideEditorStatus")
    end
  end

  if Controls.OverrideEnabled then
    Controls.OverrideEnabled.EventHandler = function(control)
      if FugSchedulerRuntime.updatingOverrideEditor then return end
      local enabled = control.Boolean
      FugSchedulerRuntime.commitScheduleEdit("Override enabled state updated", function(candidate)
        local _, override = FugSchedulerRuntime.candidateSelectedOverride(candidate)
        if not override then return false, "selected Override no longer exists" end
        override.enabled = enabled
      end, nil, "OverrideEditorStatus")
    end
  end

  if Controls.OverrideType then
    Controls.OverrideType.EventHandler = function(control)
      if FugSchedulerRuntime.updatingOverrideEditor then return end
      local overrideType = FugSchedulerRuntime.choiceId(control.String) or ""
      FugSchedulerRuntime.commitScheduleEdit("Override type updated", function(candidate)
        local scheduler, override = FugSchedulerRuntime.candidateSelectedOverride(candidate)
        if not override then return false, "selected Override no longer exists" end
        if overrideType ~= "DayPattern" and overrideType ~= "WeekPattern" then
          return false, "Override type must be Day Pattern or Week Pattern"
        end
        local patterns = overrideType == "WeekPattern" and scheduler.weekPatterns or scheduler.dayPatterns
        override.type = overrideType
        if not FugSchedulerRuntime.itemById(patterns, override.patternId) then
          if not patterns[1] then return false, "selected Override type has no available Patterns" end
          override.patternId = patterns[1].id
        end
      end, nil, "OverrideEditorStatus")
    end
  end

  if Controls.OverrideStartDate then
    Controls.OverrideStartDate.EventHandler = function(control)
      if FugSchedulerRuntime.updatingOverrideEditor then return end
      FugSchedulerRuntime.editOverrideStartDate(control.String or "")
    end
  end

  if Controls.OverrideEndDate then
    Controls.OverrideEndDate.EventHandler = function(control)
      if FugSchedulerRuntime.updatingOverrideEditor then return end
      FugSchedulerRuntime.editOverrideEndDate(control.String or "")
    end
  end

  if Controls.OverridePattern then
    Controls.OverridePattern.EventHandler = function(control)
      if FugSchedulerRuntime.updatingOverrideEditor then return end
      local patternId = FugSchedulerRuntime.choiceId(control.String) or ""
      FugSchedulerRuntime.commitScheduleEdit("Override pattern updated", function(candidate)
        local scheduler, override = FugSchedulerRuntime.candidateSelectedOverride(candidate)
        if not override then return false, "selected Override no longer exists" end
        local patterns = override.type == "WeekPattern" and scheduler.weekPatterns or scheduler.dayPatterns
        if not FugSchedulerRuntime.itemById(patterns, patternId) then
          return false, "selected Pattern is invalid for this Override type"
        end
        override.patternId = patternId
      end, nil, "OverrideEditorStatus")
    end
  end

  if Controls.AddOverride then
    Controls.AddOverride.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.addOverride() end
    end
  end

  if Controls.DuplicateOverride then
    Controls.DuplicateOverride.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.duplicateOverride() end
    end
  end

  if Controls.DeleteOverride then
    Controls.DeleteOverride.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.deleteOverride() end
    end
  end

  if Controls.MoveOverrideUp then
    Controls.MoveOverrideUp.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.moveOverride(-1) end
    end
  end

  if Controls.MoveOverrideDown then
    Controls.MoveOverrideDown.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.moveOverride(1) end
    end
  end

  if Controls.ShiftOverrideStartBackDay then
    Controls.ShiftOverrideStartBackDay.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.shiftOverrideStart(-1) end
    end
  end

  if Controls.ShiftOverrideStartForwardDay then
    Controls.ShiftOverrideStartForwardDay.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.shiftOverrideStart(1) end
    end
  end

  if Controls.ShiftOverrideStartBackWeek then
    Controls.ShiftOverrideStartBackWeek.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.shiftOverrideStart(-7) end
    end
  end

  if Controls.ShiftOverrideStartForwardWeek then
    Controls.ShiftOverrideStartForwardWeek.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.shiftOverrideStart(7) end
    end
  end

  if Controls.ShiftOverrideRangeBack then
    Controls.ShiftOverrideRangeBack.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.shiftOverrideRange(-1) end
    end
  end

  if Controls.SetOverrideRangeToday then
    Controls.SetOverrideRangeToday.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.setOverrideRangeToday() end
    end
  end

  if Controls.ShiftOverrideRangeForward then
    Controls.ShiftOverrideRangeForward.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.shiftOverrideRange(1) end
    end
  end

  if Controls.ShiftOverrideEndBackWeek then
    Controls.ShiftOverrideEndBackWeek.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.shiftOverrideRange(-7) end
    end
  end

  if Controls.ShiftOverrideEndForwardWeek then
    Controls.ShiftOverrideEndForwardWeek.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.shiftOverrideRange(7) end
    end
  end

  if Controls.SetOverrideRangeOneDay then
    Controls.SetOverrideRangeOneDay.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.setOverrideRangeOneDay() end
    end
  end

  if Controls.DateFormatPreference then
    Controls.DateFormatPreference.EventHandler = function(control)
      if FugSchedulerRuntime.updatingPreferences then return end
      local format = FugSchedulerRuntime.choiceId(control.String)
      if format ~= "DMY" and format ~= "MDY" and format ~= "ISO" then
        FugSchedulerRuntime.refreshPreferences("Invalid date format preference; retained previous value")
        return
      end
      FugSchedulerRuntime.overrideDateBuffer = nil
      FugSchedulerRuntime.refreshPreferences()
      FugSchedulerRuntime.refreshOverrideEditor("Date format preference updated")
    end
  end

  if Controls.OneShotLateToleranceSeconds then
    Controls.OneShotLateToleranceSeconds.EventHandler = function(control)
      if FugSchedulerRuntime.updatingPreferences then return end
      local value = math.max(0, math.min(
        FugSchedulerRuntime.maximumOneShotToleranceSeconds,
        math.floor((tonumber(control.Value) or 0) + 0.5)
      ))
      FugSchedulerRuntime.updatingPreferences = true
      control.Value = value
      FugSchedulerRuntime.updatingPreferences = false
      FugSchedulerRuntime.refreshPreferences("One-shot late tolerance: " .. value .. " seconds")
      FugSchedulerRuntime.logLine("One-shot late tolerance changed to " .. value .. " seconds")
    end
  end

  -- Validate and retain one destination's normalized numeric threshold selection.
  local function attachLogLevelHandler(controlName, destinationName)
    if not Controls[controlName] then return end
    Controls[controlName].EventHandler = function(control)
      if FugSchedulerRuntime.updatingPreferences then return end
      local selected = tonumber(FugSchedulerRuntime.choiceId(control.String))
      if not LogLevelLabels[selected] then
        FugSchedulerRuntime.refreshPreferences("Invalid " .. destinationName .. " level; restored its default")
        return
      end
      FugSchedulerRuntime.refreshPreferences(destinationName .. " level: " .. LogLevelLabels[selected])
      FugSchedulerRuntime.logLine(destinationName .. " level changed to " .. LogLevelLabels[selected])
    end
  end
  attachLogLevelHandler("DebugLogLevel", "Debug Output")
  attachLogLevelHandler("EventLogLevel", "Event Log")

  if Controls.OneShotExecutionLedger then
    Controls.OneShotExecutionLedger.EventHandler = function()
      if not FugSchedulerRuntime.writingOneShotLedger then FugSchedulerRuntime.reloadOneShotLedger() end
    end
  end

  if Controls.ExecutionTestClockOffsetSeconds then
    Controls.ExecutionTestClockOffsetSeconds.EventHandler = function(control)
      if FugSchedulerRuntime.updatingExecutionTestClock then return end
      FugSchedulerRuntime.updatingExecutionTestClock = true
      if System and System.IsEmulating then
        control.Value = math.max(-86400, math.min(86400, math.floor(tonumber(control.Value) or 0)))
        FugSchedulerRuntime.logLine(
          "Execution test clock offset set to " .. tostring(control.Value) .. " seconds",
          LogLevel.INFO,
          {reason = "execution clock test"}
        )
      else
        control.Value = 0
      end
      FugSchedulerRuntime.updatingExecutionTestClock = false
    end
  end

  if Controls.ConfigurationBackupCatalog then
    Controls.ConfigurationBackupCatalog.EventHandler = function()
      if FugSchedulerRuntime.writingBackupCatalog then return end
      FugSchedulerRuntime.backupCatalog = nil
      FugSchedulerRuntime.backupEntries = {}
      FugSchedulerRuntime.backupsScanned = false
      FugSchedulerRuntime.selectedBackupId = nil
      FugSchedulerRuntime.refreshBackupControls("Saved Configuration catalogue changed; refreshing metadata")
      FugSchedulerRuntime.scheduleBackupRefresh()
    end
  end
  if Controls.ConfigurationBackupSelect then
    Controls.ConfigurationBackupSelect.EventHandler = function(control)
      if FugSchedulerRuntime.updatingBackupControls then return end
      FugSchedulerRuntime.selectedBackupId = FugSchedulerRuntime.choiceId(control.String)
      FugSchedulerRuntime.inspectSelectedBackup()
    end
  end
  if Controls.SaveConfigurationBackup then
    Controls.SaveConfigurationBackup.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.requestSaveBackup() end
    end
  end
  if Controls.LoadConfigurationBackup then
    Controls.LoadConfigurationBackup.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.requestLoadBackup() end
    end
  end
  if Controls.DeleteConfigurationBackup then
    Controls.DeleteConfigurationBackup.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.requestDeleteBackup() end
    end
  end
  if Controls.ConfirmConfigurationBackupAction then
    Controls.ConfirmConfigurationBackupAction.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.confirmBackupAction() end
    end
  end
  if Controls.CancelConfigurationBackupAction then
    Controls.CancelConfigurationBackupAction.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.cancelBackupAction() end
    end
  end
  if Controls.ExportConfigurationBackup then
    Controls.ExportConfigurationBackup.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.exportSelectedBackup() end
    end
  end
  if Controls.ImportConfigurationBackup then
    Controls.ImportConfigurationBackup.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.importBackupTransfer() end
    end
  end
  if Controls.ConfigurationBackupFileSelect then
    Controls.ConfigurationBackupFileSelect.EventHandler = function(control)
      FugSchedulerRuntime.selectedBackupFileId = FugSchedulerRuntime.choiceId(control.String)
      FugSchedulerRuntime.refreshBackupFileControls("Backup file selected; Import Configuration File validates only this file")
    end
  end
  if Controls.RefreshConfigurationBackupFiles then
    Controls.RefreshConfigurationBackupFiles.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.refreshBackupFileList() end
    end
  end
  if Controls.SaveConfigurationBackupFile then
    Controls.SaveConfigurationBackupFile.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.saveSelectedBackupFile() end
    end
  end
  if Controls.ImportConfigurationBackupFile then
    Controls.ImportConfigurationBackupFile.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.importSelectedBackupFile() end
    end
  end

  if Controls.ReloadActions then
    Controls.ReloadActions.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.reloadActions() end
    end
  end

  if Controls.ReloadSchedule then
    Controls.ReloadSchedule.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.reloadSchedule() end
    end
  end

  if Controls.ResolveTestTime then
    Controls.ResolveTestTime.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.resolveSelectedTime() end
    end
  end

  if Controls.UseLiveTime then
    Controls.UseLiveTime.EventHandler = function(control)
      if not control.Boolean then return end
      if Controls.TestDateTime then Controls.TestDateTime.String = "" end
      FugSchedulerRuntime.resolveSelectedTime()
    end
  end

  if Controls.TestAction then
    Controls.TestAction.EventHandler = function(control)
      if control.Boolean then FugSchedulerRuntime.testSelectedAction() end
    end
  end
end

-- Initialize sample persistence, registries, status, and the first resolution result.
function FugSchedulerRuntime.initialize()
  FugSchedulerRuntime.startupGeneration = FugSchedulerRuntime.startupGeneration + 1
  local startupGeneration = FugSchedulerRuntime.startupGeneration
  -- Deterministic preview and execution-clock injection are developer-only runtime aids.
  FugSchedulerRuntime.clearDiagnosticTestTime("plugin runtime started", false)
  if Controls.ExecutionTestClockOffsetSeconds then
    FugSchedulerRuntime.updatingExecutionTestClock = true
    Controls.ExecutionTestClockOffsetSeconds.Value = 0
    FugSchedulerRuntime.updatingExecutionTestClock = false
  end
  -- Retain the persisted Master Enable state so a Core or runtime restart resumes the operator's saved intent.
  -- The control's DefaultValue keeps newly created plugin instances safely disabled.
  if Controls.ActionSelect then Controls.ActionSelect.Choices = {} end
  if Controls.SchedulerDefinitionSelect then Controls.SchedulerDefinitionSelect.Choices = {} end
  if Controls.SchedulerDefinitionDefaultWeekPattern then Controls.SchedulerDefinitionDefaultWeekPattern.Choices = {} end
  if Controls.InspectorSlotSelect then Controls.InspectorSlotSelect.Choices = {} end
  if Controls.InspectorPauseMode then Controls.InspectorPauseMode.Choices = {} end
  for slotNumber = 1, FugSchedulerRuntime.slotCount() do
    local pauseModeControl = countedControl("SchedulerSlotPauseMode", slotNumber)
    if pauseModeControl then pauseModeControl.Choices = {} end
  end
  if Controls.DayPatternSelect then Controls.DayPatternSelect.Choices = {} end
  if Controls.EventSelect then Controls.EventSelect.Choices = {} end
  if Controls.EventActionSelect then Controls.EventActionSelect.Choices = {} end
  if Controls.EventActionPicker then Controls.EventActionPicker.Choices = {} end
  if Controls.EventActionMode then Controls.EventActionMode.Choices = {} end
  if Controls.WeekPatternSelect then Controls.WeekPatternSelect.Choices = {} end
  if Controls.OverrideSelect then Controls.OverrideSelect.Choices = {} end
  if Controls.OverrideType then Controls.OverrideType.Choices = {} end
  if Controls.OverridePattern then Controls.OverridePattern.Choices = {} end
  if Controls.DateFormatPreference then Controls.DateFormatPreference.Choices = {} end
  if Controls.DebugLogLevel then Controls.DebugLogLevel.Choices = {} end
  if Controls.EventLogLevel then Controls.EventLogLevel.Choices = {} end
  if Controls.ConfigurationBackupSelect then Controls.ConfigurationBackupSelect.Choices = {} end
  if Controls.ConfigurationBackupFileSelect then Controls.ConfigurationBackupFileSelect.Choices = {} end
  for _, weekday in ipairs(FugSchedulerWeekdays) do
    if Controls[weekday.controlName] then Controls[weekday.controlName].Choices = {} end
  end
  if Controls.DiagnosticLogViewer then Controls.DiagnosticLogViewer.Choices = {} end
  if Controls.CurrentEventActionsViewer then Controls.CurrentEventActionsViewer.Choices = {} end
  if Controls.NextEventActionsViewer then Controls.NextEventActionsViewer.Choices = {} end
  FugSchedulerRuntime.setText("RegistryStatus", "Checking ActionSource evaluator support")
  FugSchedulerRuntime.setText("RegisteredActionCount", "0")
  FugSchedulerRuntime.setText("AssignedSchedulerSlotCount", "0")
  FugSchedulerRuntime.setText("GlobalSchedulerSlotStatus", "{}")
  FugSchedulerRuntime.setText(
    "ExecutionStatus",
    FugSchedulerRuntime.automaticExecutionEnabled() and
      "Master Enable is on; waiting for live initialisation" or
      "Master Enable is off"
  )
  FugSchedulerRuntime.setText("ScheduleStatus", "Checking persisted ScheduleData")
  FugSchedulerRuntime.setText("SchedulerDefinitionEditorStatus", "Waiting for a valid Scheduler Definition configuration")
  FugSchedulerRuntime.setText("DayPatternEditorStatus", "Waiting for a valid Day Pattern configuration")
  FugSchedulerRuntime.setText("WeekPatternEditorStatus", "Waiting for a valid Week Pattern configuration")
  FugSchedulerRuntime.setText("OverrideEditorStatus", "Waiting for a valid Override configuration")
  FugSchedulerRuntime.setText("ConfigurationBackupStatus", "Saved Configurations will load after essential scheduler startup")
  FugSchedulerRuntime.setText("ConfigurationBackupFileStatus", "Backup files not initialised")
  FugSchedulerRuntime.setText("ConfigurationBackupCatalogStatus", "Persistent catalogue not loaded")
  FugSchedulerRuntime.setText("InspectorAdvanceStatus", "Waiting for a runnable Scheduler Slot")
  FugSchedulerRuntime.setText("PreferencesStatus", "Loading preferences")
  FugSchedulerRuntime.setText("BuildDateDisplay", FugSchedulerRuntime.formatBuildDate(FugSchedulerPluginInfo.BuildTimestamp))
  FugSchedulerRuntime.refreshStatus()

  if Controls.ScheduleData and (Controls.ScheduleData.String or "") == "" then
    FugSchedulerRuntime.writingScheduleData = true
    Controls.ScheduleData.String = FugSchedulerRuntime.encodeJson(FugSchedulerRuntime.sampleSchedule())
    FugSchedulerRuntime.writingScheduleData = false
  end
  if Controls.DateFormatPreference and (Controls.DateFormatPreference.String or "") == "" then
    Controls.DateFormatPreference.String = FugSchedulerRuntime.encodeChoice("yyyy-mm-dd", "ISO")
  end
  if Controls.DebugLogLevel and (Controls.DebugLogLevel.String or "") == "" then
    Controls.DebugLogLevel.String = FugSchedulerRuntime.encodeChoice("Info", LogLevel.INFO)
  end
  if Controls.EventLogLevel and (Controls.EventLogLevel.String or "") == "" then
    Controls.EventLogLevel.String = FugSchedulerRuntime.encodeChoice("Off", LogLevel.OFF)
  end
  -- Attach handlers and load essential state in short generation-checked slices.
  Timer.CallAfter(function()
    if startupGeneration ~= FugSchedulerRuntime.startupGeneration then return end
    FugSchedulerRuntime.attachHandlers()
    FugSchedulerRuntime.refreshPreferences()
    FugSchedulerRuntime.reloadOneShotLedger()
    Timer.CallAfter(function()
      if startupGeneration ~= FugSchedulerRuntime.startupGeneration then return end
      FugSchedulerRuntime.reloadActions()
      Timer.CallAfter(function()
        if startupGeneration ~= FugSchedulerRuntime.startupGeneration then return end
        FugSchedulerRuntime.scheduleInitialized = true
        FugSchedulerRuntime.reloadSchedule()
        FugSchedulerRuntime.logLine("FugScheduler 2000 essential scheduler runtime initialised.")
        Timer.CallAfter(function()
          if startupGeneration ~= FugSchedulerRuntime.startupGeneration then return end
          FugSchedulerRuntime.initialiseBackupAdministration()
        end, 0.02)
      end, 0.02)
    end, 0.02)
  end, 0.02)
end

FugSchedulerRuntime.initialize()
