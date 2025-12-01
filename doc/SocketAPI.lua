---@class TCPMessage
---@field command string
---@field args string


SOCET_COMMANDS_ENUM =
{
    UNCNOW = 1,
}


---comment
---@param string string
---@returns TCPMessage
local function parse(string)
    local raw = 
    {
        command = SOCET_COMMANDS_ENUM.UNCNOW,
        arg = nil
    }
    return
    {
        command = raw["command"],
        arg = raw["args"],
    }
end

local subscribers = {}

---comment
---@param msg TCPMessage
local function onMessage(msg)
    local subs = subscribers[msg.command]
    if subs ~= nil then
        for _, value in ipairs(subs) do
            value(msg.args)
        end
    end
end

local socket = nil

local function listen()
    local len = 1024        -- 10 bytes
    local timeout = 10  -- ms
    local bytes_read, buffer = tcp.Read(socket, len, timeout)	
    if bytes_read > 0 then
        len = string.len(buffer)

        local msg = parse(buffer)

        if msg.command ~= SOCET_COMMANDS_ENUM.UNCNOW then
            onMessage(msg)
        end

        --tcp.Write(socket, buffer, len, timeout)
    end
end

---comment
---@param msgId any
---@param callback fun(args:string)
local function subscribeOnMessage(msgId, callback)
    if subscribers[msgId] == nil then
        subscribers[msgId] = {}
    end

    table.insert(subscribers[msgId], callback)
end

---comment
---@param msg string
local function send(msg)
    if socket and socket >0 then
        msg = ((type(msg) == "table" and tostring(msg) == nil) 
        and "TABLE" 
        or tostring(msg))
        tcp.Write(socket, msg, string.len(msg), 10)
    end
end

local print = function (...)
    send("[INFO   ] " .. tostring(...))
end
local error = function (...)
    send("[ERROR  ] " .. tostring(...))
end
local assert = function (a, b)
    if a == false then
        send("[WARNING] " .. tostring(b))
    end
end

local process =
{
    Awake  = function (ip, port)
        socket = tcp.Open(ip, port)
        if socket < 0 then
            --error("not connect to ip '".. ip .. "':" .. port)
        else
            send("======================= THIS IS DOP PANEL ON SOKET #" .. socket .. " =====================================")
        end
    end,
    Update = function ()
        listen()
    end
}


return 
{
    DebugFunctions = 
    {
        print = print,
        error = error,
        assert = assert
    },
    Process = process,
    API = 
    {
        SubscribeOnMessage = subscribeOnMessage,
        Send = send
    }
}