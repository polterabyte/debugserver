#!/bin/bash
# Docker-based server control script

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# Colors
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

case "$1" in
    start)
        echo -e "${GREEN}Starting server in Docker...${NC}"
        docker-compose up -d
        sleep 2
        if docker-compose ps | grep -q "Up"; then
            echo -e "${GREEN}Server started successfully!${NC}"
            echo -e "Web interface: ${GREEN}http://localhost:5000${NC}"
            echo -e "Settings: ${GREEN}http://localhost:5000/settings${NC}"
            echo -e "View logs: ${GREEN}docker-compose logs -f${NC}"
        else
            echo -e "${RED}Failed to start server${NC}"
            docker-compose logs
        fi
        ;;
    stop)
        echo -e "${YELLOW}Stopping server...${NC}"
        docker-compose down
        echo -e "${GREEN}Server stopped${NC}"
        ;;
    restart)
        echo -e "${YELLOW}Restarting server...${NC}"
        docker-compose restart
        sleep 2
        echo -e "${GREEN}Server restarted${NC}"
        ;;
    logs)
        docker-compose logs -f
        ;;
    status)
        docker-compose ps
        echo ""
        echo "Ports:"
        docker-compose port dop-logger 5000 2>/dev/null && echo "  Web: http://localhost:5000" || echo "  Web: Not mapped"
        docker-compose port dop-logger 65432 2>/dev/null && echo "  TCP: localhost:65432" || echo "  TCP: Not mapped"
        ;;
    build)
        echo -e "${GREEN}Building Docker image...${NC}"
        docker-compose build
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|logs|status|build}"
        echo ""
        echo "Commands:"
        echo "  start   - Start the server in Docker"
        echo "  stop    - Stop the server"
        echo "  restart - Restart the server"
        echo "  logs    - Show server logs"
        echo "  status  - Show server status"
        echo "  build   - Rebuild Docker image"
        exit 1
        ;;
esac

exit 0

