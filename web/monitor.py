#!/usr/bin/env python3
"""
DOP-100 Web Logger Server
Receives logs from Delta DOP-100 panel via TCP and serves them via web interface.
"""

import socket
import threading
import json
import os
import time
import hashlib
import re
from collections import OrderedDict
from flask import Flask, render_template, jsonify, request
from datetime import datetime

app = Flask(__name__)

# Configuration file path
CONFIG_FILE = os.path.join(os.path.dirname(__file__), 'config.json')

# Default configuration
DEFAULT_CONFIG = {
    'tcp_port': 65432,
    'web_port': 5000,
    'bind_host': '0.0.0.0',
    'poll_interval': 200
}

# Shared state
current_frame_logs = []
current_frame_log_index = {}  # Map log_id -> index in current_frame_logs
tracked_logs = OrderedDict()  # Persistent view of last values per log id
log_history = []  # Keep history of all logs (last N entries)
frame_history = []  # Keep history of frames: [{frame_id, logs: [], timestamp}]
current_frame_id = 0
MAX_LOG_HISTORY = 1000  # Maximum number of log entries to keep
MAX_FRAME_HISTORY = 100  # Maximum number of frames to keep
MAX_TRACKED_LOGS = 500  # Cap persistent log list
log_lock = threading.Lock()
active_connections = set()  # Track active TCP connections
connection_lock = threading.Lock()

# Load configuration
def load_config():
    """Load configuration from file or create default."""
    if os.path.exists(CONFIG_FILE):
        try:
            with open(CONFIG_FILE, 'r', encoding='utf-8') as f:
                config = json.load(f)
                # Merge with defaults to ensure all keys exist
                config = {**DEFAULT_CONFIG, **config}
                return config
        except Exception as e:
            print(f"Error loading config: {e}, using defaults")
    return DEFAULT_CONFIG.copy()

def save_config(config):
    """Save configuration to file."""
    try:
        with open(CONFIG_FILE, 'w', encoding='utf-8') as f:
            json.dump(config, f, indent=2, ensure_ascii=False)
        return True
    except Exception as e:
        print(f"Error saving config: {e}")
        return False

def get_server_ips():
    """Get list of server IP addresses."""
    ips = []
    windows_host_ip = None
    
    try:
        import socket
        # Get hostname
        hostname = socket.gethostname()
        # Get all IPs
        for addr in socket.getaddrinfo(hostname, None):
            ip = addr[4][0]
            if ip not in ['127.0.0.1', '::1'] and ip not in ips:
                ips.append(ip)
        
        # Try to get Windows host IP from WSL (WSL2 specific)
        # In WSL2, the Windows host IP can be found via /etc/resolv.conf
        # But we also need to check the actual Windows network IP
        try:
            # Method 1: Get from resolv.conf (WSL2 default gateway to Windows)
            with open('/etc/resolv.conf', 'r') as f:
                for line in f:
                    if line.startswith('nameserver'):
                        potential_ip = line.split()[1].strip()
                        if potential_ip and potential_ip != '127.0.0.1':
                            windows_host_ip = potential_ip
                            break
            # Method 2: Try to get actual Windows network IP by checking route
            # The Windows host in WSL2 is typically accessible via the default route
            import subprocess
            try:
                result = subprocess.run(['ip', 'route', 'show', 'default'], 
                                     capture_output=True, text=True, timeout=1)
                if result.returncode == 0:
                    # Extract IP from route (format: default via IP dev ...)
                    parts = result.stdout.split()
                    if 'via' in parts:
                        idx = parts.index('via')
                        if idx + 1 < len(parts):
                            route_ip = parts[idx + 1]
                            if route_ip and route_ip != '127.0.0.1':
                                windows_host_ip = route_ip
            except:
                pass
        except:
            pass
        
        # Also try to get external IP by connecting to a remote host
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.connect(('8.8.8.8', 80))
            external_ip = s.getsockname()[0]
            s.close()
            if external_ip not in ips:
                ips.append(external_ip)
        except:
            pass
        
        # Add Windows host IP if found (for WSL users)
        if windows_host_ip and windows_host_ip not in ips:
            ips.insert(0, windows_host_ip)  # Put Windows IP first
            
    except Exception as e:
        print(f"Error getting server IPs: {e}")
    
    return ips if ips else ['127.0.0.1']

# Load initial configuration
config = load_config()
tcp_port = config['tcp_port']
web_port = config['web_port']
bind_host = config['bind_host']


def derive_auto_log_ids(message: str):
    """Derive deterministic unique/display IDs when panel doesn't send them."""
    if not message:
        base_label = 'log'
    else:
        text = message.strip()
        if ':' in text:
            base_label = text.split(':', 1)[0].strip()
        else:
            base_label = text.split(' ', 1)[0].strip()
        if not base_label:
            base_label = text[:40].strip() or 'log'
    base_label = re.sub(r'\s+', ' ', base_label)[:40]
    hash_source = base_label.lower().encode('utf-8', errors='ignore')
    digest = hashlib.sha1(hash_source).hexdigest()[:8]
    unique_id = f"auto:{digest}"
    display_id = base_label or 'log'
    return unique_id, display_id


def process_tcp_message(data: bytes):
    """Process incoming TCP message from panel."""
    try:
        message = data.decode('utf-8', errors='ignore').strip()
        
        global log_history, current_frame_logs, frame_history, current_frame_id, current_frame_log_index, tracked_logs
        
        if message == 'FRAME_START':
            # Add current frame logs to history, then clear current
            with log_lock:
                # Save current frame to frame history if it has logs
                if current_frame_logs:
                    frame_timestamp = datetime.now().strftime('%H:%M:%S.%f')[:-3]
                    frame_logs_snapshot = [log.copy() for log in current_frame_logs]
                    frame_history.append({
                        'frame_id': current_frame_id,
                        'logs': frame_logs_snapshot,
                        'timestamp': frame_timestamp,
                        'log_count': len(frame_logs_snapshot)
                    })
                    # Keep only last MAX_FRAME_HISTORY frames
                    if len(frame_history) > MAX_FRAME_HISTORY:
                        frame_history = frame_history[-MAX_FRAME_HISTORY:]
                    
                    # Add frame separator to log history
                    separator_id = int(time.time() * 1000000)
                    log_history.append({
                        'id': separator_id,
                        'timestamp': frame_timestamp,
                        'message': f'--- Frame {current_frame_id} End ---',
                        'type': 'frame_separator'
                    })
                    # Add current frame logs to history
                    log_history.extend(frame_logs_snapshot)
                    # Keep only last MAX_LOG_HISTORY entries
                    if len(log_history) > MAX_LOG_HISTORY:
                        log_history = log_history[-MAX_LOG_HISTORY:]
                
                # Start new frame
                current_frame_id += 1
                current_frame_logs = []
                current_frame_log_index = {}
        elif message.startswith('LOG:'):
            # Extract log message
            log_payload = message[4:]  # Remove 'LOG'
            if log_payload.startswith(':'):
                log_payload = log_payload[1:]
            if log_payload.startswith(' '):
                log_payload = log_payload[1:]
            
            session_id = None
            entry_id = None
            log_msg = log_payload
            
            # New protocol: LOG:<session_id>\t<entry_id>\t<message>
            if '\t' in log_payload:
                tab_parts = log_payload.split('\t', 2)
                if len(tab_parts) == 3:
                    potential_session = tab_parts[0].strip()
                    potential_entry = tab_parts[1].strip()
                    if potential_session and potential_entry:
                        session_id = potential_session
                        entry_id = potential_entry
                        log_msg = tab_parts[2]
            
            timestamp = datetime.now().strftime('%H:%M:%S.%f')[:-3]  # HH:MM:SS.mmm
            
            with log_lock:
                # Derive unique log ID
                auto_display_id = None
                if session_id and entry_id:
                    log_unique_id = f"{session_id}:{entry_id}"
                elif entry_id:
                    log_unique_id = f"entry:{entry_id}"
                else:
                    log_unique_id, auto_display_id = derive_auto_log_ids(log_msg)
                    if not entry_id:
                        entry_id = auto_display_id
                
                log_entry = {
                    'id': log_unique_id,
                    'timestamp': timestamp,
                    'message': log_msg,
                    'type': 'log'
                }
                if session_id:
                    log_entry['session_id'] = session_id
                if entry_id:
                    log_entry['entry_id'] = entry_id
                
                if log_unique_id in current_frame_log_index:
                    idx = current_frame_log_index[log_unique_id]
                    existing_entry = current_frame_logs[idx]
                    existing_entry['timestamp'] = timestamp
                    existing_entry['message'] = log_msg
                    if session_id:
                        existing_entry['session_id'] = session_id
                    if entry_id:
                        existing_entry['entry_id'] = entry_id
                else:
                    current_frame_log_index[log_unique_id] = len(current_frame_logs)
                    current_frame_logs.append(log_entry)

                # Update persistent tracked map so rows stay visible across frames
                tracked_entry = log_entry.copy()
                tracked_entry['last_frame_id'] = current_frame_id
                if log_unique_id in tracked_logs:
                    tracked_logs[log_unique_id].update(tracked_entry)
                else:
                    tracked_logs[log_unique_id] = tracked_entry
                    if len(tracked_logs) > MAX_TRACKED_LOGS:
                        # Remove oldest tracked log to avoid unbounded growth
                        tracked_logs.popitem(last=False)
    except Exception as e:
        print(f"Error processing message: {e}")


def tcp_client_thread(conn: socket.socket, addr):
    """Handle individual TCP client connection."""
    client_info = f"{addr[0]}:{addr[1]}"
    import sys
    print(f"Client {client_info}: CONNECTED", flush=True)
    sys.stdout.flush()
    
    # Add to active connections
    with connection_lock:
        active_connections.add(client_info)
        conn_count = len(active_connections)
        print(f"Client {client_info}: CONNECTED (Total active: {conn_count})", flush=True)
        sys.stdout.flush()
    
    buffer = ''  # Buffer for incomplete messages
    
    try:
        # Set socket timeout to keep connection alive even without data
        # Connection is considered active as long as socket is open
        conn.settimeout(60.0)  # 60 second timeout
        while True:
            try:
                data = conn.recv(1024)
                if not data:
                    # Empty data means connection closed by client
                    print(f"Client {client_info}: Connection closed by client", flush=True)
                    sys.stdout.flush()
                    break
                
                # Decode and add to buffer
                buffer += data.decode('utf-8', errors='ignore')
                print(f"Client {client_info}: Received {len(data)} bytes", flush=True)
                sys.stdout.flush()
                
                # Process complete messages (ending with \n)
                while '\n' in buffer:
                    line, buffer = buffer.split('\n', 1)
                    line = line.strip()
                    if line:
                        print(f"Client {client_info}: Processing message: {line[:50]}...", flush=True)
                        sys.stdout.flush()
                        process_tcp_message(line.encode('utf-8'))
            except socket.timeout:
                # Timeout is OK - connection is still alive, just waiting for data
                # Check if socket is still valid by doing a non-blocking check
                try:
                    conn.settimeout(0.1)
                    conn.recv(1, socket.MSG_PEEK)
                    conn.settimeout(60.0)
                    # Socket is still valid, continue waiting
                except:
                    # Socket is closed
                    print(f"Client {client_info}: Socket closed during timeout check", flush=True)
                    sys.stdout.flush()
                    break
            except socket.error as e:
                if e.errno == 10054 or e.errno == 104:  # Connection reset by peer
                    print(f"Client {client_info}: Connection reset", flush=True)
                    sys.stdout.flush()
                    break
                else:
                    print(f"Error receiving from client {client_info}: {e}", flush=True)
                    sys.stdout.flush()
                    break
            except Exception as e:
                print(f"Error receiving from client {client_info}: {e}", flush=True)
                sys.stdout.flush()
                break
            
    except Exception as e:
        print(f"Error with client {client_info}: {e}", flush=True)
        import traceback
        traceback.print_exc()
        sys.stdout.flush()
    finally:
        # Remove from active connections
        with connection_lock:
            active_connections.discard(client_info)
            print(f"Client {client_info}: Removed. Active connections: {len(active_connections)}", flush=True)
            sys.stdout.flush()
        try:
            conn.close()
        except:
            pass
        print(f"Client {client_info}: DISCONNECTED", flush=True)
        sys.stdout.flush()


def tcp_server_thread():
    """TCP server thread that listens for panel connections."""
    global tcp_port, bind_host
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        server.bind((bind_host, tcp_port))
        server.listen(5)
        
        print(f"TCP Server running on {bind_host}:{tcp_port}", flush=True)
        print("Waiting for panel connections...", flush=True)
        import sys
        sys.stdout.flush()
        
        while True:
            try:
                client, addr = server.accept()
                print(f"New connection from {addr}", flush=True)
                sys.stdout.flush()
                thread = threading.Thread(target=tcp_client_thread, args=(client, addr))
                thread.daemon = True
                thread.start()
            except Exception as e:
                print(f"Error accepting connection: {e}", flush=True)
                sys.stdout.flush()
    except OSError as e:
        print(f"TCP Server bind error: {e}", flush=True)
        print(f"Trying to bind to {bind_host}:{tcp_port}", flush=True)
        import sys
        sys.stdout.flush()
    except KeyboardInterrupt:
        print("\nTCP Server shutting down...", flush=True)
    except Exception as e:
        print(f"TCP Server error: {e}", flush=True)
        import traceback
        traceback.print_exc()
    finally:
        try:
            server.close()
        except:
            pass


@app.route('/')
def index():
    """Serve the main web interface."""
    return render_template('index.html')


@app.route('/settings')
def settings():
    """Serve the settings page."""
    return render_template('settings.html')


@app.route('/api/connections')
def get_connections():
    """API endpoint to get active connections info."""
    with connection_lock:
        return jsonify({
            'connected': len(active_connections) > 0,
            'connections': len(active_connections),
            'connection_list': list(active_connections)
        })

@app.route('/api/logs')
def get_logs():
    """API endpoint to get logs from history and current frame."""
    try:
        # Get view mode parameter
        view_mode = request.args.get('mode', 'all')  # 'all' or 'frame'
        frame_id = request.args.get('frame_id', type=int)  # Specific frame ID (optional)
        
        with log_lock:
            with connection_lock:
                conn_count = len(active_connections)
                is_connected = conn_count > 0
                
                if view_mode == 'frame':
                    logs_to_return = [log.copy() for log in tracked_logs.values()]
                    total_count = len(log_history) + len(current_frame_logs)
                elif frame_id is not None:
                    # Return specific frame
                    frame = next((f for f in frame_history if f['frame_id'] == frame_id), None)
                    if frame:
                        logs_to_return = frame['logs'].copy()
                    else:
                        logs_to_return = []
                    total_count = len(log_history) + len(current_frame_logs)
                else:
                    # Return all logs (history + current frame)
                    logs_to_return = log_history + current_frame_logs
                    total_count = len(logs_to_return)
                
                return jsonify({
                    'logs': logs_to_return,
                    'count': len(logs_to_return),
                    'total': total_count,
                    'connected': is_connected,
                    'connections': conn_count,
                    'current_frame_id': current_frame_id,
                    'frame_count': len(frame_history),
                    'view_mode': view_mode
                })
    except Exception as e:
        print(f"Error in get_logs: {e}", flush=True)
        return jsonify({
            'logs': [],
            'count': 0,
            'total': 0,
            'connected': False,
            'connections': 0,
            'error': str(e)
        }), 500


@app.route('/api/frames')
def get_frames():
    """API endpoint to get frame list."""
    try:
        with log_lock:
            frames_info = []
            for frame in frame_history:
                frames_info.append({
                    'frame_id': frame['frame_id'],
                    'timestamp': frame['timestamp'],
                    'log_count': frame['log_count']
                })
            # Add current frame if it has logs
            if current_frame_logs:
                frames_info.append({
                    'frame_id': current_frame_id,
                    'timestamp': datetime.now().strftime('%H:%M:%S.%f')[:-3],
                    'log_count': len(current_frame_logs),
                    'is_current': True
                })
            return jsonify({
                'frames': frames_info,
                'current_frame_id': current_frame_id,
                'total_frames': len(frame_history)
            })
    except Exception as e:
        return jsonify({'error': str(e)}), 500

@app.route('/api/clear', methods=['POST'])
def clear_logs():
    """Clear log history."""
    global log_history, current_frame_logs, frame_history, current_frame_id, current_frame_log_index, tracked_logs
    with log_lock:
        log_history = []
        current_frame_logs = []
        current_frame_log_index = {}
        frame_history = []
        current_frame_id = 0
        tracked_logs = OrderedDict()
    return jsonify({'success': True, 'message': 'Logs cleared'})


@app.route('/api/config', methods=['GET'])
def get_config():
    """Get current configuration."""
    config_with_ips = config.copy()
    config_with_ips['server_ips'] = get_server_ips()
    return jsonify(config_with_ips)


@app.route('/api/config', methods=['POST'])
def update_config():
    """Update configuration."""
    global config, tcp_port, web_port, bind_host
    
    try:
        new_config = request.get_json()
        
        # Validate configuration
        if 'tcp_port' in new_config:
            port = int(new_config['tcp_port'])
            if port < 1 or port > 65535:
                return jsonify({'error': 'TCP port must be between 1 and 65535'}), 400
            config['tcp_port'] = port
            tcp_port = port
        
        if 'web_port' in new_config:
            port = int(new_config['web_port'])
            if port < 1 or port > 65535:
                return jsonify({'error': 'Web port must be between 1 and 65535'}), 400
            config['web_port'] = port
            web_port = port
        
        if 'bind_host' in new_config:
            host = str(new_config['bind_host']).strip()
            if not host:
                return jsonify({'error': 'Bind host cannot be empty'}), 400
            config['bind_host'] = host
            bind_host = host
        
        if 'poll_interval' in new_config:
            interval = int(new_config['poll_interval'])
            if interval < 50 or interval > 5000:
                return jsonify({'error': 'Poll interval must be between 50 and 5000 ms'}), 400
            config['poll_interval'] = interval
        
        # Save to file
        if save_config(config):
            return jsonify({
                'success': True,
                'message': 'Configuration saved. Server restart required for port changes.',
                'config': config
            })
        else:
            return jsonify({'error': 'Failed to save configuration'}), 500
            
    except ValueError as e:
        return jsonify({'error': f'Invalid value: {str(e)}'}), 400
    except Exception as e:
        return jsonify({'error': str(e)}), 500


if __name__ == '__main__':
    # Start TCP server in background thread
    tcp_thread = threading.Thread(target=tcp_server_thread)
    tcp_thread.daemon = True
    tcp_thread.start()
    
    # Start Flask web server
    print(f"Web Server starting on http://{bind_host}:{web_port}")
    print(f"Open http://localhost:{web_port} in your browser to view logs")
    print(f"Settings: http://localhost:{web_port}/settings")
    app.run(host=bind_host, port=web_port, debug=False, threaded=True)

