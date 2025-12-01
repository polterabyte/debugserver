#!/bin/bash
# DOP-100 Web Logger Server Control Script

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# Colors for output
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m' # No Color

# Function to check if server is running
is_running() {
    pgrep -f "python.*monitor.py" > /dev/null
}

# Function to start server
start_server() {
    if is_running; then
        echo -e "${YELLOW}Server is already running!${NC}"
        return 1
    fi
    
    echo -e "${GREEN}Starting server...${NC}"
    
    # Activate virtual environment and start server
    if [ -d "venv" ]; then
        source venv/bin/activate
    else
        echo -e "${YELLOW}Virtual environment not found. Creating...${NC}"
        python3 -m venv venv
        source venv/bin/activate
        pip install -q -r web/requirements.txt
    fi
    
    # Start server in background
    nohup python web/monitor.py > server.log 2>&1 &
    
    sleep 2
    
    if is_running; then
        echo -e "${GREEN}Server started successfully!${NC}"
        echo -e "Web interface: ${GREEN}http://localhost:5000${NC}"
        echo -e "Settings: ${GREEN}http://localhost:5000/settings${NC}"
        echo -e "Logs: ${GREEN}tail -f server.log${NC}"
    else
        echo -e "${RED}Failed to start server. Check server.log for details.${NC}"
        return 1
    fi
}

# Function to stop server
stop_server() {
    if ! is_running; then
        echo -e "${YELLOW}Server is not running.${NC}"
        return 1
    fi
    
    echo -e "${YELLOW}Stopping server...${NC}"
    pkill -f "python.*monitor.py"
    sleep 1
    
    if ! is_running; then
        echo -e "${GREEN}Server stopped successfully!${NC}"
    else
        echo -e "${RED}Failed to stop server. Trying force kill...${NC}"
        pkill -9 -f "python.*monitor.py"
        sleep 1
        if ! is_running; then
            echo -e "${GREEN}Server force stopped.${NC}"
        else
            echo -e "${RED}Could not stop server.${NC}"
            return 1
        fi
    fi
}

# Function to restart server
restart_server() {
    echo -e "${YELLOW}Restarting server...${NC}"
    stop_server
    sleep 1
    start_server
}

# Function to show status
show_status() {
    if is_running; then
        echo -e "${GREEN}Server is running${NC}"
        PID=$(pgrep -f "python.*monitor.py" | head -1)
        echo -e "PID: ${PID}"
        
        # Show ports
        echo -e "Ports:"
        netstat -tlnp 2>/dev/null | grep -E ':(5000|65432)' | grep python || \
        ss -tlnp 2>/dev/null | grep -E ':(5000|65432)' | grep python || \
        echo "  TCP: 65432 (panel connections)"
        echo "  Web: 5000 (browser)"
    else
        echo -e "${RED}Server is not running${NC}"
    fi
}

# Main script logic
case "$1" in
    start)
        start_server
        ;;
    stop)
        stop_server
        ;;
    restart)
        restart_server
        ;;
    status)
        show_status
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status}"
        echo ""
        echo "Commands:"
        echo "  start   - Start the server"
        echo "  stop    - Stop the server"
        echo "  restart - Restart the server"
        echo "  status  - Show server status"
        exit 1
        ;;
esac

exit 0

