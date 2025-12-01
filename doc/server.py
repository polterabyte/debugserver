import socket
from _thread import *

HOST = "0.0.0.0"

PORT = 65432

def client_thread(con: socket.socket):
    clientInfo = con.getpeername()
    print(f"Client {clientInfo}: CONNECTED\n")
    
    try:
        while True:
            data = con.recv(1024)
            if not data:  # Проверяем на пустые данные (клиент отключился)
                break
                
            message = data.decode()
            print(f"Client {clientInfo} sent: {message}")
            
            # Отправляем ответ клиенту
            response = message.encode()
            con.send(response)
            
    except Exception as e:
        print(f"Error with client {clientInfo}: {e}")
    finally:
        con.close()
        print(f"Client {clientInfo}: DISCONNECTED\n")

def main():
    server = socket.socket()
    server.bind((HOST, PORT))
    server.listen(5)
     
    print(f"Server running on {HOST}:{PORT}")
    print("Waiting for connections...")
    
    try:
        while True:
            client, addr = server.accept()
            print(f"New connection from {addr}")
            start_new_thread(client_thread, (client,))
    except KeyboardInterrupt:
        print("\nServer shutting down...")
    except Exception as e:
        print(f"Server error: {e}")
    finally:
        server.close()
        
        print("Server closed")

if __name__ == '__main__':
    main()
