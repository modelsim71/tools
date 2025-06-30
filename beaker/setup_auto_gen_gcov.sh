#!/bin/bash

# Check if running as root
if [ "$EUID" -ne 0 ]; then
    echo "Please run as root"
    exit 1
fi

if ! command -v jq &> /dev/null; then
    echo "Error: jq is required but not installed. Please install it first."
    exit 1
fi

if ! command -v curl &> /dev/null; then
    echo "Error: curl is required but not installed. Please install it first."
    exit 1
fi

# Create service file
cat > /etc/systemd/system/auto_gen_gcov.service << 'EOF'
[Unit]
Description=Auto Generate GCOV Report Service
After=network.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/auto_gen_gcov_report.sh
User=root
StandardError=append:/var/log/auto_gen_gcov.error

[Install]
WantedBy=multi-user.target
EOF

# Create timer file
cat > /etc/systemd/system/auto_gen_gcov.timer << 'EOF'
[Unit]
Description=Run Auto Generate GCOV Report every 3 days
Requires=auto_gen_gcov.service

[Timer]
OnCalendar=*-*-1,4,7,10,13,16,19,22,25,28 00:00:00
AccuracySec=1m
Persistent=true
RandomizedDelaySec=300

[Install]
WantedBy=timers.target
EOF

# Create the main script
cat > /usr/local/bin/auto_gen_gcov_report.sh << 'EOF'
#!/bin/bash
DURATION=$((60 * 60 * 24 * 60))

# Create directory for JSON file
mkdir -p /etc/auto_gen_gcov

# Download JSON file
JSON_URL="https://gitlab.cee.redhat.com/kernel-qe/networking/network-qe/-/raw/main/gcov/networking.json"
JSON_FILE="/etc/auto_gen_gcov/kernel.json"

echo "Downloading JSON file from $JSON_URL..."
if curl -s -f -o "$JSON_FILE" "$JSON_URL"; then
    echo "Successfully downloaded JSON file"
else
    echo "Failed to download JSON file" | tee -a /var/log/auto_gen_gcov.error
    exit 0
fi

if [ ! -f "$JSON_FILE" ]; then
    echo "Error: JSON file not found" | tee -a /var/log/auto_gen_gcov.error
    exit 0
fi

length=$(jq -r ".data | length" "$JSON_FILE")
for ((i=0; i<$length; i++)); do
    kernel=$(jq -r ".data[$i].kernel" "$JSON_FILE")
    date=$(jq -r ".data[$i].date" "$JSON_FILE")

    current=$(date +%s)
    target=$(date -d "$date" +%s)
    if [ $((current - target)) -gt $DURATION ]; then
        continue
    fi

    echo "Generating gcov report for $kernel"
    sudo gen_gcov_report.sh -p ssh -t NETWORK -s networking $kernel
    if [ $? -ne 0 ]; then
        echo "Failed to generate gcov report for $kernel" | tee -a /var/log/auto_gen_gcov.error
    fi
done
EOF

# Set execute permission for the script
chmod +x /usr/local/bin/auto_gen_gcov_report.sh

BIN_URL="https://gitlab.cee.redhat.com/kernel-qe/kernel/-/raw/master/networking/tools/gen_gcov_report.sh"
BIN_FILE="/usr/local/bin/gen_gcov_report.sh"
if curl -s -f -o "$BIN_FILE" "$BIN_URL"; then
    echo "Successfully downloaded gen_gcov_report.sh"
else
    echo "Failed to download gen_gcov_report.sh" | tee -a /var/log/auto_gen_gcov.error
    exit 1
fi
chmod +x $BIN_FILE

# Create log files
touch /var/log/auto_gen_gcov.error
chmod 644 /var/log/auto_gen_gcov.error

# Reload systemd
systemctl daemon-reload

# Enable and start the timer
systemctl enable auto_gen_gcov.timer
systemctl start auto_gen_gcov.timer

# Check status
echo "Service status:"
systemctl status auto_gen_gcov.service
echo -e "\nTimer status:"
systemctl status auto_gen_gcov.timer

echo "Installation complete. The service will run every 3 days."
echo "Logs will be written to:"
echo "- /var/log/auto_gen_gcov.error"