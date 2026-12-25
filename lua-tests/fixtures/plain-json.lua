-- The JSON that a double of Script Extender needs to share files with the real runner code.
local function encode(value)
    if type(value) == "string" then
        return '"' .. value:gsub('[%c"\\]', function(char) return ("\\u%04x"):format(char:byte()) end) .. '"'
    elseif type(value) ~= "table" then
        return tostring(value)
    end
    local parts = {}
    if #value > 0 or next(value) == nil then
        for index, item in ipairs(value) do parts[index] = encode(item) end
        return "[" .. table.concat(parts, ",") .. "]"
    end
    for key, item in pairs(value) do parts[#parts + 1] = encode(tostring(key)) .. ":" .. encode(item) end
    return "{" .. table.concat(parts, ",") .. "}"
end

local LITERALS = { ["true"] = true, ["false"] = false }
local function decode(text)
    local position = 1
    local function token(pattern)
        local first, last, capture = text:find("^%s*" .. pattern, position)
        if first == nil then return nil end
        position = last + 1
        return capture or true
    end
    local read
    local function members(close, item)
        if token(close) then return end
        repeat item() until not token(",")
        assert(token(close), "invalid JSON")
    end
    read = function()
        local result = {}
        if token("{") then
            members("}", function()
                local key = assert(token('"([^"]*)"'), "invalid JSON")
                assert(token(":"), "invalid JSON")
                result[key] = read()
            end)
            return result
        elseif token("%[") then
            members("%]", function() result[#result + 1] = read() end)
            return result
        end
        local characters = token('"([^"\\]*)"')
        if characters then return characters end
        local word = assert(token("([%w%.%-]+)"), "invalid JSON")
        if LITERALS[word] ~= nil then return LITERALS[word] end
        return assert(math.tointeger(tonumber(word)) or tonumber(word), "invalid JSON")
    end
    return read()
end

return { Encode = encode, Decode = decode }
