FROM python:3.11-slim

WORKDIR /app

# Install system dependencies
RUN apt-get update && apt-get install -y \
    net-tools \
    iproute2 \
    && rm -rf /var/lib/apt/lists/*

# Copy requirements and install Python dependencies
COPY web/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

# Copy application files
COPY web/ ./web/
COPY dop_lib/ ./dop_lib/

# Expose ports
EXPOSE 5000 65432

# Set working directory to web folder
WORKDIR /app/web

# Run the server
CMD ["python", "monitor.py"]

