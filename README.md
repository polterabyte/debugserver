# DOP-100 Web Logger

Simple web application for monitoring logs from Delta DOP-100 operator panels in real-time. Displays logs grouped by execution frame/cycle.

## Features

- Real-time log monitoring via web browser
- Frame-based log grouping (shows logs from last completed cycle)
- Stable, panel-generated log IDs with persistent per-ID tracking (no flicker)
- Simple TCP-based protocol
- Easy-to-use Lua library for DOP-100 panels
- Dark-themed web interface
- Web-based configuration interface

## Project Structure

```
debugserver/
├── web/
│   ├── monitor.py          # Flask server + TCP receiver
│   ├── requirements.txt    # Python dependencies
│   ├── config.json         # Server configuration (auto-created)
│   └── templates/
│       ├── index.html      # Web interface
│       └── settings.html   # Settings page
├── dop_lib/
│   └── dop_client.lua      # Lua library for DOP-100 panel
├── test_sim.lua            # Test simulation script
└── doc/                    # Documentation and examples
```

## Installation

### Option 1: Docker (Recommended for WSL/Windows)

1. Build and start with Docker:
```bash
./docker-start.sh build   # Build Docker image (first time)
./docker-start.sh start    # Start the server
```

Or using docker-compose directly:
```bash
docker-compose up -d
```

2. The server will be accessible from Windows network at:
   - Web interface: `http://<your-windows-ip>:5000`
   - TCP port: `<your-windows-ip>:50001` (mapped from container port 65432)

**Note:** Port 50001 is used instead of 65432 due to Windows/WSL port restrictions. Update your DOP-100 panel configuration to use port 50001.

### Option 2: Direct Python (WSL/Linux)

1. Install Python dependencies:
```bash
pip install -r web/requirements.txt
```

2. Start the server using the control script:
```bash
./start_server.sh start
```

Or manually:
```bash
python web/monitor.py
```

The server will:
- Listen on TCP port `65432` for panel connections (configurable)
- Serve web interface on `http://localhost:5000` (configurable)
- Create `web/config.json` with default settings on first run

## Server Control Scripts

### Docker (Recommended)
```bash
./docker-start.sh start    # Start the server in Docker
./docker-start.sh stop     # Stop the server
./docker-start.sh restart  # Restart the server
./docker-start.sh logs     # View logs
./docker-start.sh status   # Show server status
./docker-start.sh build    # Rebuild Docker image
```

### Direct Python
```bash
./start_server.sh start    # Start the server
./start_server.sh stop     # Stop the server
./start_server.sh restart  # Restart the server
./start_server.sh status   # Show server status
```

The scripts automatically:
- Create virtual environment if needed (Python)
- Install dependencies
- Run server in background
- Log output to `server.log` (Python) or Docker logs

## Usage

### On DOP-100 Panel

1. Copy `dop_lib/dop_client.lua` to your panel's project directory
2. In your Lua script, initialize the client:

```lua
local client = require('dop_client')

-- Initialize connection (call once, e.g., in Awake function)
client.init('192.168.1.100', 65432)  -- Replace with your server IP
```

3. In your cycle script (Update function):

```lua
function Update()
    -- IMPORTANT: Always call start_frame() at the beginning of each cycle
    client.start_frame()
    
    -- Send logs
    client.log("status", "Processing started")
    client.print("Variable value:", some_variable, client.id("var_value"))
    client.error("Something went wrong")
    
    -- Your normal code here...
end
```

**Important Notes:**
- You **must** call `client.start_frame()` at the beginning of each cycle/Update function
- Without `start_frame()`, logs won't be properly grouped by frame
- The connection status in the web interface shows as "Connected" when the panel is connected, even if no logs are sent yet
- Every log message automatically receives a **session-wide unique ID** generated on the panel.  
  You can also provide your own stable ID (e.g. `client.log("TEMP_SENSOR", "Temperature:", current_temp)`).  
  The server will derive a deterministic ID from the text (prefix before `:`) when you don't provide one, so repeated lines like `upper task name: ...` keep the same row and never vanish between frames. The web UI keeps one row per ID, updates it in-place, and shows the ID tag near the timestamp so values never flicker or disappear between frames.  
  For `client.print`, you can optionally pass `client.id("MY_LABEL")` as the last argument (or duplicate the label after the message, e.g. `client.print("upper task name: 'foo'", "upper task name")`) to force a specific ID.

### Web Interface

1. Open `http://localhost:5000` in your browser
2. Logs from the last completed frame will be displayed automatically
3. The interface auto-refreshes every 200ms (configurable)
4. Click "Settings" to configure server parameters:
   - TCP port for panel connections
   - Web port for browser access
   - Bind host (IP address)
   - Poll interval (refresh rate)

**Note:** Changes to TCP port, Web port, or Bind host require server restart to take effect.

## Testing

Run the simulation script to test locally:

```bash
lua test_sim.lua
```

This simulates a DOP-100 panel sending logs using the mock API.

## Protocol

The TCP protocol is simple text-based:

- `FRAME_START\n` — Signals the start of a new execution frame.
- `LOG:<session_id>\t<entry_id>\t<message>\n` — Sends/updates a log line.

Where:
- `session_id` is generated on the panel when it connects (UUID-like string).
- `entry_id` is an incrementing counter by default, but you may pass any custom ID through `client.log("...", "MY_ID")`.
- `message` is the human-readable text.

> **Compatibility:** The server still accepts the legacy `LOG: <message>` format, but unique IDs are required to get flicker-free updates in the browser.

## Notes

- Logs are grouped by frame: the web interface shows logs from the last **completed** cycle
- This prevents flickering during active execution
- The panel must call `start_frame()` at the beginning of each cycle

## WSL (Windows Subsystem for Linux) Setup

If you're running the server in WSL2 and need to connect from Windows network:

1. **Find your Windows IP address** (e.g., `192.168.1.13`)
2. **Configure port forwarding in Windows** (run in PowerShell as Administrator):
   ```powershell
   netsh interface portproxy add v4tov4 listenport=65432 listenaddress=0.0.0.0 connectport=65432 connectaddress=<WSL_IP>
   ```
   Replace `<WSL_IP>` with the WSL IP shown in the web interface.

3. **Or use Windows IP directly**: The web interface shows the Windows host IP (first IP in the list) - use that IP in your DOP-100 panel configuration.

4. **Firewall**: Make sure Windows Firewall allows connections on port 65432.

**Alternative**: Run the server directly on Windows instead of WSL if network access is critical.

