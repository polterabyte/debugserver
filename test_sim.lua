--[[
Test simulation script for DOP-100 Web Logger
Simulates a DOP-100 panel sending logs to the web server.

Usage:
    lua test_sim.lua

This script uses the mock_hmi_api.lua to simulate the panel environment.
Make sure mock_hmi_api.lua is in the same directory or adjust the path.
]]

-- Load mock API
local api = dofile('doc/mock_hmi_api.lua')

-- Override tcp functions to use mock
tcp = api.tcp
sys = api.sys

-- Load the client library
local client = dofile('dop_lib/dop_client.lua')

-- Configuration
local SERVER_IP = '127.0.0.1'
local SERVER_PORT = 65432

print("=== DOP-100 Logger Test Simulation ===")
print("Connecting to server at " .. SERVER_IP .. ":" .. SERVER_PORT)

-- Initialize connection
local ok, err = client.init(SERVER_IP, SERVER_PORT)
if not ok then
    print("ERROR: " .. tostring(err))
    os.exit(1)
end

print("Connected successfully!")
print("Starting simulation cycle...")
print("")

-- Simulate multiple cycles
local cycle_count = 0
local max_cycles = 10

while cycle_count < max_cycles do
    cycle_count = cycle_count + 1
    
    -- Start of frame
    client.start_frame()
    
    -- Simulate some work with logs
    client.log("cycle_status", "=== Cycle " .. cycle_count .. " started ===")
    client.print("[INFO] Initializing variables")
    
    -- Simulate reading some memory values
    api.mem.inter.Write(0, 100 + cycle_count)
    api.mem.inter.Write(1, 200 + cycle_count)
    local val1 = api.mem.inter.Read(0)
    local val2 = api.mem.inter.Read(1)
    
    client.print("[INFO] Memory values - Addr 0:", val1, "Addr 1:", val2)
    client.log("mem_0", string.format("Memory[0]=%d", val1))
    client.log("mem_1", string.format("Memory[1]=%d", val2))
    
    -- Simulate some conditional logic
    if cycle_count % 3 == 0 then
        client.warning("Cycle is divisible by 3")
    end
    
    if cycle_count == 5 then
        client.error("Simulated error at cycle 5")
    end
    
    -- Simulate file operation
    if cycle_count == 1 then
        client.print("[INFO] Opening test file")
        local ret, fh = api.file.Open(0, "test.txt", 0)
        if ret == 1 then
            client.print("[INFO] File opened, handle:", fh)
        else
            client.error("Failed to open file, error:", fh)
        end
    end
    
    -- Simulate link communication
    if cycle_count % 2 == 0 then
        client.print("[INFO] Reading from link")
        local link_val = api.link.Read("{Link1}1@D0")
        client.log("link_value", string.format("Link value: %s", tostring(link_val)))
        client.print("[INFO] Link value:", link_val)
    end
    
    client.log("cycle_progress", string.format("Cycle %d progress: %d%%", cycle_count, cycle_count * 10))
    client.log("cycle_status", "=== Cycle " .. cycle_count .. " completed ===")
    
    -- Small delay to simulate real execution time
    -- In real panel, this would be the natural cycle time
    api.sys.Sleep(100)  -- Mock sleep doesn't actually delay, but shows intent
end

print("")
print("Simulation completed after " .. cycle_count .. " cycles")
print("Check http://localhost:5000 in your browser to see the logs")

-- Keep connection open for a bit to see final logs
api.sys.Sleep(500)

client.close()
print("Connection closed")

