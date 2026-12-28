package serverctl

import (
	"encoding/json"
	"errors"
	"strconv"
	"strings"
	"time"
)

// The Server screen's buttons, the same in every app.
type action struct {
	ID     string `json:"id"`
	Title  string `json:"title"`
	Detail string `json:"detail"`
	// Confirm is what the app asks first; "" runs right away.
	Confirm string `json:"confirm"`
	script  string
}

const rawURL = "https://raw.githubusercontent.com/aegisdigitalsolutions/bondtun/main/tools"

// engineJob runs a server-engine.sh mode as its own systemd unit and shows its
// log until it ends. The work belongs to the server, so it finishes even when
// the phone drops off. Only one engine job at a time, the nightly one included.
func engineJob(unit, args string) string {
	return `state() { systemctl show -p ActiveState --value "$1" 2>/dev/null; }
busy() { case "$(state "$1")" in active|activating|deactivating|reloading) return 0 ;; esac; return 1; }
follow() {
  journalctl -u "$1" -f -n "$2" -o cat --since "$since" & j=$!
  trap 'kill $j 2>/dev/null' EXIT
  while busy "$1"; do sleep 2; done
  sleep 1
}
since=$(date '+%Y-%m-%d %H:%M:%S')
for u in bondtun-engine-update.service bondtun-app-update.service bondtun-app-rollback.service; do
  if busy $u; then
    echo "The server is already changing its engine, so nothing new was started. This is what it's doing:"
    since="-1h"; follow $u 40
    echo; echo "That one ended. Tap again if you still need this."
    exit 0
  fi
done
systemctl reset-failed ` + unit + `.service 2>/dev/null || true
systemd-run --quiet --unit=` + unit + ` bash -c 'curl -fsSL ` + rawURL + `/server-engine.sh -o /run/` + unit + `.sh && bash /run/` + unit + `.sh ` + args + `' || exit 1
follow ` + unit + `.service all
if systemctl is-failed --quiet ` + unit + `.service; then echo; echo "It failed. Bondtun is $(state mqvpn-server)."; exit 1; fi
echo; echo "Done. Bondtun is $(state mqvpn-server)."
systemctl is-active --quiet mqvpn-server`
}

var actions = []action{
	{
		ID: "log", Title: "Live log", Detail: "What the server is doing, as it happens.",
		script: `exec journalctl -u mqvpn-server -n 100 -f -o short`,
	},
	{
		ID: "check", Title: "Full check", Detail: "Is everything running, and will it come back by itself. Changes nothing.",
		script: `set -o pipefail; curl -fsSL ` + rawURL + `/server-health.sh | bash -s -- --check-only`,
	},
	{
		ID: "restart", Title: "Restart Bondtun", Detail: "Restarts the VPN part of the server. Takes a few seconds.",
		Confirm: "Every device drops off Bondtun for a few seconds, then reconnects.",
		script: `systemctl reset-failed mqvpn-server 2>/dev/null || true
echo "Restarting…"
systemctl restart mqvpn-server
sleep 2; a=$(systemctl show -p MainPID --value mqvpn-server)
sleep 4; b=$(systemctl show -p MainPID --value mqvpn-server)
if systemctl is-active --quiet mqvpn-server && [ "$a" != 0 ] && [ "$a" = "$b" ]; then
  echo "Bondtun is running again and staying up."
else
  echo "Bondtun is NOT staying up. Its last lines:"
  journalctl -u mqvpn-server -n 30 --no-pager -o short
  exit 1
fi`,
	},
	{
		ID: "update", Title: "Update Bondtun", Detail: "Gets the newest server engine. It checks every night anyway.",
		Confirm: "If there is a new engine, every device drops off for a few seconds while it is swapped in. If the new one doesn't stay up, the old one goes back by itself.",
		script:  engineJob("bondtun-app-update", "--auto"),
	},
	{
		ID: "rollback", Title: "Go back to the first engine", Detail: "The engine the server had before Bondtun's own. For when an update broke it.",
		Confirm: "This puts the original engine back and drops every device for a few seconds. Bondtun's own server changes are off until a full engine install (SETUP.md).",
		script:  engineJob("bondtun-app-rollback", "--rollback"),
	},
	{
		ID: "reboot", Title: "Reboot the server", Detail: "The whole machine. Takes a minute or two.",
		Confirm: "The whole server restarts. Every device is without Bondtun for a minute or two, and so is this screen.",
		script:  `echo "Rebooting. Connect again in a minute or two."; (sleep 1; systemctl reboot) >/dev/null 2>&1 &`,
	},
}

// Actions is the buttons, as JSON: [{id, title, detail, confirm}].
func Actions() string {
	b, _ := json.Marshal(actions)
	return string(b)
}

// Run starts a button's command.
func (c *Client) Run(id string) (*Stream, error) {
	for _, a := range actions {
		if a.ID == id {
			return c.stream(asRoot(a.script), 0, 0)
		}
	}
	return nil, errors.New("no such button: " + id)
}

func quote(s string) string { return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'" }

// asRoot runs a bash script as root: straight away for root, else with sudo,
// which must not need a password (there is nowhere to type one).
func asRoot(script string) string {
	q := quote(script)
	return "sh -c " + quote(`if [ "$(id -u)" = 0 ]; then exec bash -c "$1"; fi
if ! sudo -n true 2>/dev/null; then echo "This account isn't root and sudo wants a password. Sign in as root, or use the terminal."; exit 1; fi
exec sudo -n bash -c "$1"`) + " sh " + q
}

const statusScript = `u=mqvpn-server
echo "active=$(systemctl is-active $u 2>/dev/null)"
echo "since=$(systemctl show $u -p ActiveEnterTimestampMonotonic --value 2>/dev/null)"
echo "restarts=$(systemctl show $u -p NRestarts --value 2>/dev/null)"
echo "uptime=$(cut -d. -f1 /proc/uptime)"
echo "load=$(cut -d' ' -f1 /proc/loadavg)"
echo "cpus=$(nproc)"
awk '/^MemTotal/ {t=$2} /^MemAvailable/ {a=$2} END {print "memtotal=" t; print "memfree=" a}' /proc/meminfo
echo "disk=$(df --output=pcent / | tail -1 | tr -dc 0-9)"
echo "agent=$(systemctl is-active bondtun-agent 2>/dev/null)"
echo "built=$(stat -c %Y /usr/local/bin/mqvpn 2>/dev/null)"
echo "now=$(date +%s)"
[ -f /var/run/reboot-required ] && echo "reboot=1" || echo "reboot=0"`

type statusRow struct {
	Title string `json:"title"`
	Value string `json:"value"`
	// State: "good", "warn", "bad" or "" (plain).
	State string `json:"state"`
}

// Status is how the server is right now, as JSON rows: [{title, value, state}].
// It needs no root and changes nothing.
func (c *Client) Status() (string, error) {
	out, err := c.output("sh -c "+quote(statusScript), 15*time.Second)
	if err != nil {
		return "", errors.New("couldn't read the server's status: " + firstLine(out, err))
	}
	b, err := json.Marshal(statusRows(out))
	return string(b), err
}

func statusRows(out string) []statusRow {
	v := map[string]string{}
	for _, l := range strings.Split(out, "\n") {
		if k, val, ok := strings.Cut(strings.TrimSpace(l), "="); ok {
			v[k] = val
		}
	}
	num := func(k string) float64 { f, _ := strconv.ParseFloat(v[k], 64); return f }
	var rows []statusRow
	add := func(title, value, state string) { rows = append(rows, statusRow{title, value, state}) }

	switch v["active"] {
	case "active":
		text := "Running"
		if up := num("uptime") - num("since")/1e6; num("since") > 0 && up >= 0 {
			text += " for " + span(up)
		}
		add("Bondtun", text, "good")
	case "activating", "reloading":
		add("Bondtun", "Starting", "warn")
	case "":
		add("Bondtun", "Not installed here", "bad")
	default:
		add("Bondtun", "NOT running ("+v["active"]+")", "bad")
	}
	if n := num("restarts"); n > 0 {
		add("Came back by itself", strconv.Itoa(int(n))+"×", "warn")
	}
	if a := v["agent"]; a != "" && a != "active" {
		add("Countries and device list", "Not running", "warn")
	}
	add("Server up", span(num("uptime")), "")
	if v["load"] != "" {
		state := "good"
		if c := num("cpus"); c > 0 && num("load") > c {
			state = "warn"
		}
		add("Load", v["load"]+" on "+v["cpus"]+" CPU", state)
	}
	if t := num("memtotal"); t > 0 {
		state := "good"
		if num("memfree") < 150*1024 {
			state = "warn"
		}
		add("Memory free", strconv.Itoa(int(num("memfree")/1024))+" of "+strconv.Itoa(int(t/1024))+" MB", state)
	}
	if v["disk"] != "" {
		state := "good"
		if d := num("disk"); d >= 95 {
			state = "bad"
		} else if d >= 85 {
			state = "warn"
		}
		add("Disk used", v["disk"]+"%", state)
	}
	if b := num("built"); b > 0 {
		add("Engine installed", span(num("now")-b)+" ago", "")
	}
	if v["reboot"] == "1" {
		add("System update", "Waiting for a reboot", "warn")
	}
	return rows
}

// span is seconds as "3 d 4 h", "2 h 5 min" or "40 s".
func span(sec float64) string {
	s := int(max(sec, 0))
	d, h, m := s/86400, s%86400/3600, s%3600/60
	switch {
	case d > 0:
		return strconv.Itoa(d) + " d " + strconv.Itoa(h) + " h"
	case h > 0:
		return strconv.Itoa(h) + " h " + strconv.Itoa(m) + " min"
	case m > 0:
		return strconv.Itoa(m) + " min"
	}
	return strconv.Itoa(s) + " s"
}
