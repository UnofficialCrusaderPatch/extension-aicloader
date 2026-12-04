local writeInteger = core.writeInteger
local readInteger = core.readInteger

local AICharacterName = require("characters")

local Personality = require("personality")

local addresses = require("addresses")
local getAIStartAddress = addresses.getAIStartAddress

local FailureHandling = {
  WARN_LOG = "WARN_LOG",
  ERROR_LOG = "ERROR_LOG",
  FATAL_LOG = "FATAL_LOG",
  CHAT_TEXT = "CHAT_TEXT",
}

local failureHandlingSetting = FailureHandling.ERROR_LOG
local commandsActive = false

local isInitialized = false
local layoutUnavailable = false
local vanillaAIC = {}

local additionalAIC = require("additional")

local transactions = require("transactions").new({
  additional = additionalAIC,
  validate = Personality.getAndValidateAicValue,
  isWarning = Personality.isValidationWarning,
  index = function(field) return Personality.aiFieldIndex[field] end,
  read = function(aiType, index) return readInteger(getAIStartAddress(aiType) + index * 4) end,
  write = function(aiType, index, value) writeInteger(getAIStartAddress(aiType) + index * 4, value) end,
  defaults = function(aiType)
    local values = {}
    local address = getAIStartAddress(aiType)
    for index = 0, 168 do values[index] = vanillaAIC[address + index * 4] end
    for index, value in pairs(Personality.receiveResetOfOverridenValues(aiType)) do values[index] = value end
    return values
  end,
})

local function reportUpdateFailure(message, failureHandlingOverride, reason)
  if transactions.isPoisoned() then
    log(FATAL, message)
    error(message, 0)
  end
  local failureHandling = failureHandlingOverride or failureHandlingSetting
  if failureHandling == FailureHandling.WARN_LOG then
    log(WARNING, message)
  elseif failureHandling == FailureHandling.FATAL_LOG then
    log(FATAL, message)
  elseif commandsActive and failureHandling == FailureHandling.CHAT_TEXT then
    modules.commands:displayChatText(message)
  elseif failureHandling == FailureHandling.ERROR_LOG then
    log(Personality.isValidationWarning(reason) and WARNING or ERROR, message)
  else
    log(ERROR, message)
  end
end

local AICharacterTitle = {}
for name, index in pairs(AICharacterName) do
  AICharacterTitle[index] = name:sub(1, 1) .. name:sub(2):lower()
end

-- With applied set, the reason describes the value that was written instead.
local function fieldFailureReporter(aiType, action, failureHandlingOverride)
  aiType = AICharacterTitle[aiType] or aiType
  return function(field, reason, applied)
    local printable, text = pcall(tostring, reason)
    text = printable and text or "(error without a message)"
    reportUpdateFailure(applied and string.format("AI '%s' %s %s", aiType, field, text)
      or string.format("AI '%s' could not finish %s '%s': %s", aiType, action, field, text),
      failureHandlingOverride, reason)
  end
end

local function receiveValidAiType(aiType)
  if type(aiType) == "string" then
    local aiInteger = AICharacterName[string.upper(aiType)]
    if aiInteger ~= nil then
      return aiInteger
    end
    error("no ai exists with the name: " .. aiType)
  end

  if type(aiType) ~= "number" then
    error("AI type must be a name or a number.", 0)
  end
  local index = math.tointeger(aiType)
  if not index or index < 1 or index > 16 then
    Personality.rejectValue("AI type must be a whole number from 1 to 16. Received " .. aiType .. ".")
  end
  return index
end

local earlyUpdateReported = false
local function initializedCheck(updating)
  if isInitialized then
    return true
  end
  if layoutUnavailable then return false end

  if updating then
    if not earlyUpdateReported then
      earlyUpdateReported = true
      log(ERROR, "An AI personality change was skipped because AIC Loader was not ready.")
    end
  else
    log(WARNING, "AIC Loader was not ready. Request skipped.")
  end
  return false
end

local function saveVanillaAIC()
  local vanillaStartAddr = getAIStartAddress(1)
  local vanillaEndAddr = getAIStartAddress(16) + 4 * 168
  for addr = vanillaStartAddr, vanillaEndAddr, 4 do
    vanillaAIC[addr] = readInteger(addr)
  end
end

-- You can consider this a forward declaration
local namespace = {}

-- available only for the command module and not part of the documentation until the command module is fully added
local commands = {
  onCommandSetAICValue = function(command)
    if not initializedCheck(true) then
      return
    end

    local aiType, fieldName, value = command:match("^/setAICValue ([A-Za-z0-9_]+) ([A-Za-z0-9_]+) ([A-Za-z0-9_]+)$")
    if aiType == nil or fieldName == nil or value == nil then
      modules.commands:displayChatText(
        "invalid command: " .. command .. " usage: " ..
        "/setAICValue [aiType: 1-16 or AI character type] [field name] [value]"
      )
    else
      namespace:setAICValue(aiType, fieldName, value, FailureHandling.CHAT_TEXT)
    end
  end,

  onCommandLoadAICsFromFile = function(command)
    if not initializedCheck(true) then
      return
    end

    local path = command:match("^/loadAICsFromFile ([A-Za-z0-9_ /.:-]+)$")
    if path == nil then
      modules.commands:displayChatText(
        "invalid command: " .. command .. " usage: " ..
        "/loadAICsFromFile [path]"
      )
    else
      namespace:overwriteAICsFromFile(path, FailureHandling.CHAT_TEXT)
    end
  end,
}

-- functions you want to expose to the outside world
namespace = {
  enable = function(self, config)
    if type(config) ~= "table" then
      if config ~= nil then log(ERROR, "AIC Loader settings must be a table.") end
      config = {}
    end
    local mode = config.failureHandling
    if mode ~= nil then
      if type(mode) ~= "string" then
        log(ERROR, "AIC Loader failureHandling must be a string. Using ERROR_LOG.")
      elseif FailureHandling[mode] == nil then
        log(WARNING, "AIC Loader failureHandling is unknown. Using ERROR_LOG.")
      end
    end
    failureHandlingSetting = FailureHandling[mode] or FailureHandling.ERROR_LOG

    local files = {}
    if config.aicFiles ~= nil then
      if type(config.aicFiles) ~= "table" then
        log(ERROR, "AIC Loader aicFiles must be an array.")
      else
        local invalid
        for index, fileName in pairs(config.aicFiles) do
          if type(index) ~= "number" or index % 1 ~= 0 or index < 1 then
            invalid = true
          elseif type(fileName) ~= "string" then
            log(ERROR, "AIC Loader aicFiles entry " .. index .. " must be a string.")
          elseif fileName ~= "" then
            files[#files + 1] = index
          end
        end
        if invalid then
          log(ERROR, "AIC Loader aicFiles must be an array.")
          files = {}
        end
        table.sort(files)
        for index, source in ipairs(files) do files[index] = config.aicFiles[source] end
      end
    end

    local ok, resolved, reason = pcall(addresses.resolve)
    layoutUnavailable = not ok or not resolved
    if layoutUnavailable then
      log(ERROR, "AIC Loader personality updates are off: " .. tostring(ok and reason or resolved))
      return
    end

    commandsActive = not not modules.commands
    if commandsActive then
      modules.commands:registerCommand("setAICValue", commands.onCommandSetAICValue)
      modules.commands:registerCommand("loadAICsFromFile", commands.onCommandLoadAICsFromFile)
    end

    hooks.registerHookCallback("afterInit", function()
      saveVanillaAIC()

      isInitialized = true

      -- call override reset here, since initialization is through
      for _, aiType in pairs(AICharacterName) do
        local resetValues = Personality.receiveResetOfOverridenValues(aiType)
        if next(resetValues) ~= nil then
          local vanillaStartAddr = getAIStartAddress(aiType)

          for index, resetValue in pairs(resetValues) do
            writeInteger(vanillaStartAddr + index * 4, resetValue)
          end
        end
      end

      for _, fileName in ipairs(files) do
        local applied, problem = pcall(namespace.overwriteAICsFromFile, namespace, fileName)
        if applied then
          log(INFO, "Overwritten AIC values from file: " .. fileName)
        elseif transactions.isPoisoned() then
          return
        else
          log(ERROR, "AIC Loader could not read " .. fileName .. ": " .. tostring(problem))
        end
      end

      log(INFO, "AIC loader initialized.")
    end)
  end,

  disable = function(self)
    if not initializedCheck() then
      return
    end
    log(DEBUG, "AIC loader disable called. Does nothing.")
  end,

  -- Native modules need the same resolved storage used by all Loader accessors.
  -- Metadata is available before afterInit; reading values still follows the
  -- normal game lifecycle. Returning a fresh table prevents metadata mutation.
  getNativeAICLayout = function(self)
    if not layoutUnavailable then pcall(addresses.resolve) end
    local address = not layoutUnavailable and getAIStartAddress(1)
    if address then
      return {version=1, address=address, characters=addresses.characters, stride=addresses.stride}
    end
  end,

  getAICValue = function(self, aiType, aicField)
    if not initializedCheck() then
      return
    end

    local status, err = pcall(function()
      aiType = receiveValidAiType(aiType)

      local additional = additionalAIC[aicField]
      if additional then
        return additional.handlerFunction(aiType, nil)
      end

      local aicAddr = getAIStartAddress(aiType)
      local fieldIndex = Personality.aiFieldIndex[aicField]
      if fieldIndex == nil then
        error(string.format("Unknown AIC field: '%s'", aicField), 0)
      end
      local rawValue = core.readInteger(aicAddr + (4 * fieldIndex))

      -- TODO: improve return results for enum values that have string names

      return rawValue
    end)

    if status ~= true then
      error(err)
    end

    return err -- is the result
  end,

  setAICValue = function(self, aiType, aicField, aicValue, failureHandlingOverride)
    transactions.assertMutable()
    if not initializedCheck(true) then
      return
    end

    local report = fieldFailureReporter(aiType, "setting", failureHandlingOverride)
    local limited
    local status, err = pcall(function()
      local index = receiveValidAiType(aiType)

      if transactions.update(index, {[aicField] = aicValue}, false, report) then return end

      local additional = additionalAIC[aicField]
      if additional then
        additional.handlerFunction(index, aicValue)
        return
      end

      local aicAddr = getAIStartAddress(index)
      local fieldIndex, fieldValue
      fieldIndex, fieldValue, limited = Personality.getAndValidateAicValue(aicField, aicValue)
      writeInteger(aicAddr + (4 * fieldIndex), fieldValue)
      --TODO: optimize by writing a longer array of bytes... (would only apply to native AIC structure)
    end)

    if not status then
      report(aicField, err)
    elseif limited then
      report(aicField, limited, true)
    end
  end,

  overwriteAIC = function(self, aiType, aicSpec, failureHandlingOverride)
    transactions.assertMutable()
    if not initializedCheck(true) then
      return
    end

    local index
    local status, result = pcall(function()
      index = receiveValidAiType(aiType)
      if transactions.hasProviders() then
        return transactions.update(index, aicSpec, false,
          fieldFailureReporter(aiType, "setting", failureHandlingOverride))
      end
    end)
    if not status then
      local printable, reason = pcall(tostring, result)
      reportUpdateFailure(string.format("Could not update the personality for AI '%s': %s", aiType,
        printable and reason or "(error without a message)"), failureHandlingOverride, result)
      if Personality.isValidationWarning(result) then return false, reason end
      return false, result
    end
    if result then return true end

    for name, value in pairs(aicSpec) do
      namespace:setAICValue(aiType, name, value, failureHandlingOverride)
    end
  end,

  overwriteAICsFromFile = function(self, aicFilePath, failureHandlingOverride)
    if not initializedCheck(true) then
      return
    end

    local file = assert(io.open(aicFilePath, "rb"))
    local spec, problem = file:read("*all")
    file:close()
    assert(spec, problem)

    local aicSpec = yaml.parse(spec)
    local aics = type(aicSpec) == "table" and aicSpec.AICharacters
    assert(type(aics) == "table", "AICharacters must be a table.")

    for _, aic in pairs(aics) do
      if type(aic) ~= "table" or type(aic.Personality) ~= "table"
        or (type(aic.Name) ~= "string" and type(aic.Name) ~= "number") then
        log(ERROR, "AIC Loader skipped a malformed AICharacters entry in " .. aicFilePath .. ".")
      else
        namespace:overwriteAIC(aic.Name, aic.Personality, failureHandlingOverride)
      end
    end
  end,

  resetAIC = function(self, aiType)
    transactions.assertMutable()
    if not initializedCheck(true) then
      return
    end
    aiType = receiveValidAiType(aiType)

    if transactions.update(aiType, {}, true, fieldFailureReporter(aiType, "resetting")) then return end

    local vanillaStartAddr = getAIStartAddress(aiType)
    local vanillaEndAddr = vanillaStartAddr + 4 * 168
    for addr = vanillaStartAddr, vanillaEndAddr, 4 do
      writeInteger(addr, vanillaAIC[addr])
    end

    for index, resetValue in pairs(Personality.receiveResetOfOverridenValues(aiType)) do
      writeInteger(vanillaStartAddr + index * 4, resetValue)
    end

    for _, additional in pairs(additionalAIC) do
      additional.resetFunction(aiType)
    end
  end,

  setAICValueOverride = function(self, aicField, index, valueFunction, resetFunction)
    transactions.assertMutable()
    local additional = additionalAIC[aicField]
    if additional and additional.owner then
      error(string.format("AIC field '%s' is owned by '%s'.", aicField, additional.owner), 0)
    end
    Personality.setAICValueOverride(aicField, index, valueFunction, resetFunction)
  end,

  setAdditionalAICValue = function(self, aicField, handlerFunction, resetFunction)
    transactions.assertMutable()
    local additional = additionalAIC[aicField]
    if additional and additional.owner then
      error(string.format("AIC field '%s' is owned by '%s'.", aicField, additional.owner), 0)
    end
    if handlerFunction == nil then
      additionalAIC[aicField] = nil
      return
    end
    if not handlerFunction or type(handlerFunction) ~= "function" then
      error(string.format("Received no valid handler function for additional AIC with name '%s'.", aicField), 0)
    end
    if not resetFunction or type(resetFunction) ~= "function" then
      error(string.format("Received no valid reset function for additional AIC with name '%s'.", aicField), 0)
    end
    if additionalAIC[aicField] then
      log(WARNING,
        string.format("Replacing current handler for additional AIC with name %s. Is this intended?", aicField))
    end
    additionalAIC[aicField] = {
      handlerFunction = handlerFunction,
      resetFunction = resetFunction,
    }
  end,

  registerAdditionalAICValue = function(self, owner, aicField, handlerFunction, resetFunction)
    transactions.assertMutable()
    if type(owner) ~= "string" or owner == "" then
      error("An additional AIC owner must be a nonempty module name.", 0)
    end
    if type(aicField) ~= "string" or aicField == "" then
      error("An additional AIC field must have a nonempty name.", 0)
    end
    if Personality.hasAICField(aicField) then
      error(string.format("AIC field '%s' is already a native field or override.", aicField), 0)
    end
    local additional = additionalAIC[aicField]
    if additional then
      error(string.format("AIC field '%s' is already registered by '%s'.",
        aicField, additional.owner or "an unowned legacy handler"), 0)
    end
    if type(handlerFunction) ~= "function" or type(resetFunction) ~= "function" then
      error(string.format("AIC field '%s' requires handler and reset functions.", aicField), 0)
    end
    additionalAIC[aicField] = {
      owner = owner,
      handlerFunction = handlerFunction,
      resetFunction = resetFunction,
    }
  end,

  unregisterAdditionalAICValue = function(self, owner, aicField)
    transactions.assertMutable()
    local additional = additionalAIC[aicField]
    if not additional or not additional.owner or additional.owner ~= owner then
      error(string.format("AIC field '%s' is not registered by '%s'.", tostring(aicField), tostring(owner)), 0)
    end
    additionalAIC[aicField] = nil
  end,

  getAdditionalAICValueOwner = function(self, aicField)
    local additional = additionalAIC[aicField]
    return additional and additional.owner or nil
  end,

  registerAICUpdateProvider = function(self, owner, provider)
    transactions.register(owner, provider)
  end,

  rejectInvalidAICValue = function(self, message)
    assert(type(message) == "string", "An invalid AIC value diagnostic must be a string.")
    Personality.rejectValue(message)
  end,
}

return namespace, {
  public = {
    "getAICValue",
    "setAICValue",
    "resetAIC",
    "overwriteAIC",
    "overwriteAICsFromFile",
  }
}
