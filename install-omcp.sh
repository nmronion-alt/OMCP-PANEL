#!/usr/bin/env bash
set -Eeuo pipefail
# OMCP installer for Ubuntu/Debian. Supports systemd VPS and no-systemd shells.
REPO="https://raw.githubusercontent.com/nmronion-alt/OMCP-PANEL/main"
APP="/opt/omcp"
DATA="/var/lib/omcp"
MODE="${OMCP_INSTALL_MODE:-nonipv4}"
if [[ "$MODE" != "ipv4" && "$MODE" != "nonipv4" ]]; then echo "Invalid OMCP install mode."; exit 1; fi
if [[ "${EUID}" -ne 0 ]]; then echo "Run with sudo/root: sudo bash install-omcp.sh"; exit 1; fi
if ! command -v apt-get >/dev/null; then echo "Supported target: Ubuntu/Debian."; exit 1; fi
if [[ "$MODE" == "nonipv4" && -L /etc/nginx/sites-enabled/omcp ]]; then
  rm -f /etc/nginx/sites-enabled/omcp
  if command -v nginx >/dev/null 2>&1 && nginx -t >/dev/null 2>&1; then systemctl reload nginx 2>/dev/null || service nginx reload 2>/dev/null || true; fi
fi
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y python3 python3-paramiko git curl ca-certificates openjdk-21-jre-headless
if [[ "$MODE" == "nonipv4" ]]; then DEBIAN_FRONTEND=noninteractive apt-get install -y openssh-client; fi
DEBIAN_FRONTEND=noninteractive apt-get install -y cpulimit >/dev/null 2>&1 || true
# Install Java 25 when the configured Ubuntu/Debian repositories provide it; Java 21 remains the baseline.
if apt-cache show openjdk-25-jre-headless >/dev/null 2>&1; then
  DEBIAN_FRONTEND=noninteractive apt-get install -y openjdk-25-jre-headless
fi
# Open the dedicated SFTP listener in UFW when UFW is already active. Cloud firewalls need a separate rule.
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then ufw allow 2022/tcp || true; fi

# tunnl.gg uses the system OpenSSH client and does not require a Cloudflare account.
id omcp >/dev/null 2>&1 || useradd --system --home-dir "$DATA" --create-home --shell /usr/sbin/nologin omcp
install -d -o root -g omcp -m 0750 "$APP"
install -d -o omcp -g omcp -m 0750 "$DATA" "$DATA/servers" "$DATA/backups"
OMCP_MODE="$MODE" OMCP_PANEL_HOST="${OMCP_PANEL_HOST:-}" OMCP_PUBLIC_IPV4="${OMCP_PUBLIC_IPV4:-}" python3 - <<'PY'
import json,os,pathlib
p=pathlib.Path("/var/lib/omcp/deployment.json")
try: data=json.loads(p.read_text())
except Exception: data={}
data.update({"mode":os.environ["OMCP_MODE"],"panel_host":os.environ.get("OMCP_PANEL_HOST",""),"public_ipv4":os.environ.get("OMCP_PUBLIC_IPV4","")})
tmp=p.with_suffix(".tmp"); tmp.write_text(json.dumps(data,indent=2)); tmp.replace(p)
PY
chown omcp:omcp "$DATA/deployment.json"
chmod 0640 "$DATA/deployment.json"
curl -fsSL "$REPO/agent/omcp_agent.py" -o "$APP/omcp_agent.py.new"
curl -fsSL "$REPO/index.html" -o "$APP/index.html.new"
install -d -o root -g omcp -m 0750 "$APP/admin"
for asset in index.html admin.css admin.js admin.ts; do
  curl -fsSL "$REPO/admin/$asset" -o "$APP/admin/$asset.new"
done
# Publish only fully downloaded files; retain the existing user/server data directory untouched.
mv "$APP/omcp_agent.py.new" "$APP/omcp_agent.py"
mv "$APP/index.html.new" "$APP/index.html"
for asset in index.html admin.css admin.js admin.ts; do mv "$APP/admin/$asset.new" "$APP/admin/$asset"; done
# Validate the complete agent source before stopping/restarting the existing process.
python3 -m py_compile "$APP/omcp_agent.py"
chown root:omcp "$APP/omcp_agent.py" "$APP/index.html" "$APP/admin/"*
chmod 0640 "$APP/omcp_agent.py" "$APP/index.html" "$APP/admin/"*

start_tunnel() {
  [[ "$MODE" == "nonipv4" ]] || return 0
  install -d -o omcp -g omcp -m 0750 "$DATA"
  if [[ -s "$DATA/tunnel.pid" ]]; then
    old_pid="$(cat "$DATA/tunnel.pid" 2>/dev/null || true)"
    if [[ "$old_pid" =~ ^[0-9]+$ ]] && kill -0 "$old_pid" 2>/dev/null; then
      old_cmd="$(tr '\0' ' ' <"/proc/$old_pid/cmdline" 2>/dev/null || true)"
      [[ "$old_cmd" == *"proxy.tunnl.gg"* ]] && kill "$old_pid" 2>/dev/null || true
    fi
  fi
  rm -f "$DATA/tunnel.pid" "$DATA/panel-url" "$DATA/panel-url.tmp"
  : >"$DATA/tunnel.log"
  chown omcp:omcp "$DATA/tunnel.log"
  runuser -u omcp -- bash -c 'nohup ssh -t -R 80:localhost:8765 -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -o ExitOnForwardFailure=yes -o StrictHostKeyChecking=accept-new proxy.tunnl.gg > /var/lib/omcp/tunnel.log 2>&1 < /dev/null & echo $! > /var/lib/omcp/tunnel.pid'
  echo "Starting tunnl.gg reverse tunnel..."
  for _ in {1..90}; do
    PANEL_URL="$(grep -Eo 'https?://[A-Za-z0-9.-]+(:[0-9]+)?' "$DATA/tunnel.log" 2>/dev/null | head -n 1 || true)"
    if [[ "$PANEL_URL" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?$ ]]; then
      printf '%s\n' "$PANEL_URL" >"$DATA/panel-url.tmp"
      chown omcp:omcp "$DATA/panel-url.tmp"
      chmod 0640 "$DATA/panel-url.tmp"
      mv -f "$DATA/panel-url.tmp" "$DATA/panel-url"
      echo
      echo "=================================================="
      echo "OMCP PANEL LINK IS HERE: $PANEL_URL"
      echo "=================================================="
      return 0
    fi
    if [[ -s "$DATA/tunnel.pid" ]] && ! kill -0 "$(cat "$DATA/tunnel.pid")" 2>/dev/null; then break; fi
    sleep 1
  done
  echo "ERROR: tunnl.gg did not provide a public URL."
  echo "Tunnel log: sudo tail -n 80 $DATA/tunnel.log"
  return 1
}
stop_tunnel() {
  if [[ -s "$DATA/tunnel.pid" ]]; then
    local pid cmd
    pid="$(cat "$DATA/tunnel.pid" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
      cmd="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)"
      [[ "$cmd" == *"proxy.tunnl.gg"* ]] && kill "$pid" 2>/dev/null || true
    fi
  fi
  rm -f "$DATA/tunnel.pid"
}

# Ask for the first administrator during an interactive install. Existing accounts are never overwritten.
configure_first_admin() {
  local status required existing username email password confirm payload response
  status=""; for _ in {1..20}; do status="$(curl -fsS --max-time 5 http://127.0.0.1:8765/api/setup/status 2>/dev/null || true)"; [[ -n "$status" ]] && break; sleep 1; done
  required="$(printf '%s' "$status" | python3 -c 'import json,sys; print("yes" if json.load(sys.stdin).get("setupRequired") else "no")' 2>/dev/null || echo no)"
  if [[ "$required" != "yes" ]]; then echo "Existing administrator account detected; keeping current credentials."; return 0; fi
  if [[ ! -r /dev/tty ]]; then echo "No interactive terminal detected. Complete first-admin setup from the OMCP setup page."; return 0; fi
  existing="$(printf '%s' "$status" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("setupUsername") or "")' 2>/dev/null || true)"
  echo
  echo "===== OMCP FIRST ADMIN SETUP ====="
  if [[ -n "$existing" ]]; then username="$existing"; echo "Securing existing legacy admin: $username"; else read -r -p "Admin username: " username </dev/tty; fi
  read -r -p "Admin email: " email </dev/tty
  read -r -p "Admin password (10-128 characters, visible): " password </dev/tty
  read -r -p "Confirm admin password (visible): " confirm </dev/tty
  if [[ "$password" != "$confirm" ]]; then echo "Passwords did not match. Complete setup from the OMCP setup page."; unset password confirm; return 0; fi
  payload="$(OMCP_SETUP_USERNAME="$username" OMCP_SETUP_EMAIL="$email" OMCP_SETUP_PASSWORD="$password" python3 -c 'import json,os; print(json.dumps({"username":os.environ["OMCP_SETUP_USERNAME"],"email":os.environ["OMCP_SETUP_EMAIL"],"password":os.environ["OMCP_SETUP_PASSWORD"]}))')"
  response="$(printf '%s' "$payload" | curl -fsS --max-time 15 -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:8765/api/setup 2>&1)" || { echo "Admin setup failed: $response"; unset password confirm payload; return 0; }
  printf '%s' "$response" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("Administrator created: "+d["user"]["username"] if d.get("user") else "Administrator setup completed")'
  unset password confirm payload response
}

rm -f "$DATA/panel-url.tmp" "$DATA/panel-url"
SYSTEMD_STATE=""
SYSTEMD_OK=0
if command -v systemctl >/dev/null 2>&1; then
  SYSTEMD_STATE="$(systemctl is-system-running 2>/dev/null || true)"
  # Do not trust the mere presence of systemctl or /run/systemd files.
  # PID 1 must actually be systemd and the manager bus must answer.
  PID1_EXE="$(readlink -f /proc/1/exe 2>/dev/null || true)"
  if [[ "$PID1_EXE" == *systemd* ]] && systemctl is-active --quiet default.target 2>/dev/null; then
    SYSTEMD_OK=1
  fi
fi
if [[ "$SYSTEMD_OK" == "1" ]]; then
  cat >/etc/systemd/system/omcp.service <<'UNIT'
[Unit]
Description=OMCP Onion Minecraft Panel
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=omcp
Group=omcp
WorkingDirectory=/opt/omcp
Environment=OMCP_HOST=127.0.0.1
Environment=OMCP_PORT=8765
Environment=OMCP_DATA=/var/lib/omcp
Environment=OMCP_WEB=/opt/omcp/index.html
ExecStart=/usr/bin/python3 /opt/omcp/omcp_agent.py
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=/var/lib/omcp
UMask=0027
[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable omcp
  if systemctl is-active --quiet omcp; then systemctl restart omcp; else systemctl start omcp; fi
  sleep 2
  configure_first_admin
  if [[ "$MODE" == "nonipv4" ]]; then
    start_tunnel
  else
    stop_tunnel
    systemctl disable --now omcp-tunnel.service 2>/dev/null || true
  fi
  echo "OMCP service status:"
  systemctl --no-pager --full status omcp || true
  echo "First-run Admin setup: sudo journalctl -u omcp -n 80 --no-pager"
  if [[ "$MODE" == "nonipv4" ]]; then echo "Tunnel URL/log: sudo tail -n 40 /var/lib/omcp/tunnl.log"; fi
else
  echo "systemd is not usable (state: ${SYSTEMD_STATE:-unavailable}); using background-process mode."
  if [[ -f "$DATA/agent.pid" ]] && kill -0 "$(cat "$DATA/agent.pid")" 2>/dev/null; then
    old_pid="$(cat "$DATA/agent.pid")"
    echo "Restarting existing OMCP process (PID $old_pid) to load updated files."
    kill "$old_pid" 2>/dev/null || true
    for _ in {1..20}; do kill -0 "$old_pid" 2>/dev/null || break; sleep 0.25; done
  fi
  rm -f "$DATA/agent.pid"
  runuser -u omcp -- sh -c 'nohup env OMCP_HOST=127.0.0.1 OMCP_PORT=8765 OMCP_DATA=/var/lib/omcp OMCP_WEB=/opt/omcp/index.html /usr/bin/python3 /opt/omcp/omcp_agent.py </dev/null >>/var/lib/omcp/agent.log 2>&1 & echo $! >/var/lib/omcp/agent.pid'
  sleep 2
  if [[ -f "$DATA/agent.pid" ]] && kill -0 "$(cat "$DATA/agent.pid")" 2>/dev/null; then
    echo "OMCP background process started (PID $(cat "$DATA/agent.pid"))."
    configure_first_admin
  else
    echo "OMCP did not start. Recent log:"
    tail -n 60 "$DATA/agent.log" 2>/dev/null || true
    exit 1
  fi
  echo "First-run Admin setup / startup log: sudo cat $DATA/agent.log"
  if [[ "$MODE" == "nonipv4" ]]; then
    start_tunnel
    echo "Stop this tunnel: sudo kill \$(cat $DATA/tunnel.pid)"
  else
    stop_tunnel
  fi
  echo "Stop this no-systemd panel: sudo kill \$(cat $DATA/agent.pid)"
fi
echo
echo "OMCP panel listener: http://127.0.0.1:8765"
if [[ "$MODE" == "nonipv4" ]]; then echo "Panel is bound to localhost. tunnl.gg HTTPS tunnel reconnects automatically using a persistent SSH identity."; else echo "IPv4 mode selected. No panel tunnel is started."; fi
echo "OpenJDK 21 was installed. Verify with: java -version"
echo "Cloud Shell sessions are temporary; processes and files may be lost when the session ends."
if [[ "$MODE" == "nonipv4" ]]; then echo "Free tunnl.gg links have a 2-hour idle timeout and a 24-hour maximum session; automatic reconnect reuses the same SSH-key URL."; fi 
if [[ "$MODE" == "nonipv4" ]]; then echo "This tunnel is for the panel's HTTPS URL only; Minecraft servers still need a separate TCP relay."; fi

if [[ "$MODE" == "nonipv4" ]]; then
  echo "Panel is bound to localhost. tunnl.gg runs using the requested SSH reverse-forward command."
  echo "Tunnel log: sudo tail -n 80 $DATA/tunnel.log"
  echo "Tunnel PID: sudo cat $DATA/tunnel.pid"
  echo "This tunnel is for the panel HTTPS URL only; Minecraft servers need a separate TCP relay."
else
  echo "IPv4 mode selected. No panel tunnel is started."
fi
echo "OpenJDK 21 was installed. Verify with: java -version"
echo "Cloud Shell sessions are temporary; processes and files may be lost when the session ends."
