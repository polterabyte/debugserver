--[[
DOP-100 Client Library for Web Logger
Simple library to send logs from Delta DOP-100 panel to web server.

Usage:
    local client = require('dop_client')
    client.init('192.168.1.100', 65432)
    
    -- In your cycle script:
    client.start_frame()
    client.log("Starting cycle")
    client.print("Variable value:", some_var)
]]

local dop_client = {}

local socket = nil
local server_ip = nil
local server_port = nil
local connected = false
local session_id = nil
local log_counter = 0
local sys_api = rawget(_G, 'sys')

local function get_tick()
    if sys_api and sys_api.GetTick then
        return sys_api.GetTick()
    end
    -- Fallback to math.random without seeding if sys is unavailable (e.g., desktop tests)
    return math.floor((math.random() * 1000000))
end

local function seed_random_once()
    if not dop_client._seeded then
        local tick = get_tick() or 0
        math.randomseed((tick % 1000000) + 1)
        dop_client._seeded = true
    end
end

local function get_timestamp()
    if sys_api and sys_api.GetDate and sys_api.GetTime then
        local year, month, day = sys_api.GetDate()
        local hour, minute, second = sys_api.GetTime()
        return string.format("%04d%02d%02d%02d%02d%02d",
            year or 0, month or 0, day or 0, hour or 0, minute or 0, second or 0)
    elseif sys_api and sys_api.GetTick then
        return string.format("T%010d", sys_api.GetTick())
    else
        return string.format("T%010d", get_tick())
    end
end

local function generate_session_id()
    seed_random_once()
    local timestamp = get_timestamp()
    local random_part = math.random(1000, 9999)
    return string.format("%s-%04d", timestamp, random_part)
end

local function ensure_session()
    if not session_id then
        session_id = generate_session_id()
        log_counter = 0
    end
end

local function next_log_id()
    log_counter = log_counter + 1
    return tostring(log_counter)
end

local function trim(str)
    return (tostring(str or ''):gsub('^%s+', ''):gsub('%s+$', ''))
end

local function extract_label_prefix(message)
    if type(message) ~= "string" then return nil end
    local prefix = message:match("^%s*([^:]+):")
    if prefix then
        prefix = trim(prefix)
        if prefix ~= '' then
            return prefix
        end
    end
    return nil
end

local function extract_custom_id_from_args(args)
    local count = #args
    if count == 0 then return nil end
    local last = args[count]
    if type(last) == "table" and last.__log_id then
        table.remove(args, count)
        return tostring(last.__log_id)
    end
    if type(last) == "string" then
        local first_str = nil
        for i = 1, count - 1 do
            if type(args[i]) == "string" then
                first_str = args[i]
                break
            end
        end
        if first_str then
            local prefix = extract_label_prefix(first_str)
            if prefix and trim(last) == prefix then
                table.remove(args, count)
                return prefix
            end
        end
    end
    return nil
end

--- Initialize connection to web logger server
--- @param ip string Server IP address
--- @param port number Server port (default: 65432)
function dop_client.init(ip, port)
    server_ip = ip
    server_port = port or 65432
    
    if socket and socket > 0 then
        tcp.Close(socket)
    end
    
    socket = tcp.Open(ip, port)
    if socket < 0 then
        connected = false
        return false, "Failed to connect to " .. ip .. ":" .. port
    else
        connected = true
        session_id = generate_session_id()
        log_counter = 0
        return true
    end
end

--- Send a message to the server
--- @param msg string Message to send
local function send(msg)
    if not connected or not socket or socket <= 0 then
        return false
    end
    
    local msg_str = tostring(msg)
    local len = string.len(msg_str)
    local timeout = 10  -- ms
    local result = tcp.Write(socket, msg_str, len, timeout)
    return result > 0
end

--- Signal the start of a new execution frame/cycle
function dop_client.start_frame()
    ensure_session()
    send("FRAME_START\n")
end

--- Send a log message
--- Usage:
---   dop_client.log("log_id", "Message text")
---   dop_client.log("log_id", "Value:", value)
---   dop_client.log("Message without id") -- fallback legacy mode
function dop_client.log(id_or_message, ...)
    ensure_session()
    local arg_count = select('#', ...)
    
    -- Legacy single-argument mode: treat the first parameter as the message
    if arg_count == 0 then
        local entry_id = next_log_id()
        local message = tostring(id_or_message)
        local payload = string.format("LOG:%s\t%s\t%s\n", tostring(session_id), entry_id, message)
        send(payload)
        return
    end
    
    -- New mode: first argument is ID, remaining arguments form the message
    local raw_id = id_or_message
    if type(raw_id) == "table" and raw_id.__log_id then
        raw_id = raw_id.__log_id
    end
    local entry_id = raw_id and tostring(raw_id) or next_log_id()
    
    local parts = {}
    for i = 1, arg_count do
        table.insert(parts, tostring(select(i, ...)))
    end
    local message = table.concat(parts, " ")
    local payload = string.format("LOG:%s\t%s\t%s\n", tostring(session_id), entry_id, message)
    send(payload)
end

--- Send/update a log message with explicit ID
--- @param log_id string|number Stable log identifier
--- @param message string Log message
function dop_client.log_with_id(log_id, message)
    if not log_id then
        return dop_client.log(message)
    end
    dop_client.log(message, log_id)
end

--- Get current session identifier
function dop_client.get_session_id()
    return session_id
end

--- Reset session (will generate new IDs for subsequent logs)
function dop_client.reset_session()
    session_id = nil
    log_counter = 0
end

--- Print function that sends formatted output to server
--- @param ... any Variable arguments to format
function dop_client.print(...)
    local args = {...}
    local custom_id = extract_custom_id_from_args(args)
    local parts = {}
    for i = 1, #args do
        local arg = args[i]
        if type(arg) == "table" then
            table.insert(parts, "TABLE")
        else
            table.insert(parts, tostring(arg))
        end
    end
    local message = table.concat(parts, " ")
    if custom_id then
        dop_client.log(custom_id, message)
    else
        dop_client.log(message)
    end
end

--- Helper to wrap a custom log ID for print-like helpers
--- @param id string|number
function dop_client.id(id)
    return { __log_id = tostring(id or '') }
end

--- Error logging function
--- @param ... any Variable arguments to format
function dop_client.error(...)
    local args = {...}
    local parts = {}
    for i = 1, #args do
        table.insert(parts, tostring(args[i]))
    end
    local message = "[ERROR] " .. table.concat(parts, " ")
    dop_client.log(message)
end

--- Warning logging function
--- @param ... any Variable arguments to format
function dop_client.warning(...)
    local args = {...}
    local parts = {}
    for i = 1, #args do
        table.insert(parts, tostring(args[i]))
    end
    local message = "[WARNING] " .. table.concat(parts, " ")
    dop_client.log(message)
end

--- Check connection status
--- @return boolean True if connected
function dop_client.is_connected()
    if not socket or socket <= 0 then
        return false
    end
    local status = tcp.GetStatus(socket)
    connected = (status == 1)
    return connected
end

--- Close connection
function dop_client.close()
    if socket and socket > 0 then
        tcp.Close(socket)
        socket = nil
        connected = false
    end
end

return dop_client

