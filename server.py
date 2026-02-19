import os
import socket
import uvicorn
from fastapi import FastAPI, UploadFile, File, Form
from zeroconf import ServiceInfo, Zeroconf
import socket
import threading

# --- CONFIGURATION ---
BACKUP_DIR = r"C:\MyPhotoBackups"  # Change this to your preferred path
PORT = 8000

app = FastAPI()

# Create main backup folder if not exists
if not os.path.exists(BACKUP_DIR):
    os.makedirs(BACKUP_DIR)

def get_local_ip():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("8.8.8.8", 80))
        ip = s.getsockname()[0]
    except Exception:
        ip = "127.0.0.1"
    finally:
        s.close()
    return ip

# --- API ENDPOINTS ---

@app.get("/")
def read_root():
    return {"status": "Server is running", "backup_dir": BACKUP_DIR}

@app.get("/existing-files")
def list_files():
    """Returns a list of all files in ALL subfolders so the phone knows what to skip."""
    existing_files = []
    for root, dirs, files in os.walk(BACKUP_DIR):
        for file in files:
            existing_files.append(file)
    return {"files": existing_files}

@app.post("/upload")
async def upload_file(file: UploadFile = File(...), folder: str = Form("Unsorted")):
    """Receives a file AND a folder name, creates the folder, and saves the file."""
    try:
        # 1. Sanitize folder name (remove unsafe characters)
        safe_folder = "".join([c for c in folder if c.isalnum() or c in " _-"]).strip()
        if not safe_folder:
            safe_folder = "Unsorted"

        # 2. Create the sub-folder path (e.g., C:\MyBackups\Camera)
        target_dir = os.path.join(BACKUP_DIR, safe_folder)
        os.makedirs(target_dir, exist_ok=True)

        # 3. Save the file inside that folder
        file_path = os.path.join(target_dir, file.filename)
        
        # Check if file exists to avoid overwriting (optional safety)
        if os.path.exists(file_path):
            return {"status": "skipped", "reason": "exists"}

        with open(file_path, "wb") as buffer:
            while chunk := await file.read(1024 * 1024):  # Read in 1MB chunks
                buffer.write(chunk)
        
        print(f"✅ Saved: {safe_folder}\{file.filename}")
        return {"status": "success", "folder": safe_folder}

    except Exception as e:
        print(f"❌ Error: {e}")
        return {"status": "error", "detail": str(e)}

# --- NETWORK DISCOVERY (mDNS) ---
def register_service():
    ip_address = get_local_ip()
    print(f"🚀 Server starting at http://{ip_address}:{PORT}")
    print(f"📂 Saving photos to: {BACKUP_DIR}")
    
    info = ServiceInfo(
        "_photobackup._tcp.local.",
        "MyBackupServer._photobackup._tcp.local.",
        addresses=[socket.inet_aton(ip_address)],
        port=PORT,
        properties={},
        server="my-backup-server.local.",
    )
    zeroconf = Zeroconf()
    zeroconf.register_service(info)
    return zeroconf

if __name__ == "__main__":
    zeroconf = register_service()
    try:
        uvicorn.run(app, host="0.0.0.0", port=PORT)
    finally:
        zeroconf.unregister_all_services()
        zeroconf.close()