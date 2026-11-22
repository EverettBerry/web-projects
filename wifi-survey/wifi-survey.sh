#!/usr/bin/env bash
# wifi-survey: measure Wi-Fi room by room, change the router, measure again.
#
#   bash wifi-survey.sh kitchen            test this room
#   bash wifi-survey.sh living room        room names can have spaces
#   bash wifi-survey.sh kitchen --after    retest a room after a router change
#   bash wifi-survey.sh report             summary tables, copied for Claude
#
# A run takes about a minute: signal and link rate, 30 pings each to the
# router and to 1.1.1.1, then a download/upload test. Stand where people
# actually use their devices and keep still until it finishes.
#
# macOS: system_profiler, ping, networkQuality (all built in).
# Linux: iw or nmcli, ping, curl against speed.cloudflare.com.
# Results are saved in wifi-survey-data/ next to this script.

set -u

HERE=$(cd "$(dirname "$0")" 2>/dev/null && pwd) || HERE=$PWD
DATA=${WIFI_SURVEY_DATA:-$HERE/wifi-survey-data}
CSV=$DATA/results.csv
SCANS=$DATA/scans
HEADER="timestamp,phase,room,os,ssid,bssid,band,channel,width_mhz,phy,rssi_dbm,noise_dbm,snr_db,link_mbps,router_ms,router_jitter_ms,router_loss_pct,internet_ms,internet_jitter_ms,internet_loss_pct,down_mbps,up_mbps,same_channel_networks,visible_networks"

die() { echo "wifi-survey: $*" >&2; exit 1; }
say() { printf '  %s\n' "$*" >&2; }
# Make a value safe for the CSV and for IFS='|' splitting.
clean() { printf '%s' "$1" | tr ',|"\r\n' '     ' | sed 's/^ *//; s/ *$//'; }

usage() {
  cat >&2 <<'EOF'
usage:
  bash wifi-survey.sh <room name>            test the room you're standing in
  bash wifi-survey.sh <room name> --after    retest after changing the router
  bash wifi-survey.sh report                 compare rooms, copy results for Claude
EOF
  exit "${1:-0}"
}

case "$(uname -s)" in
  Darwin) OS=mac ;;
  Linux) OS=linux ;;
  *) die "only macOS and Linux are supported" ;;
esac

IFACE='' SSID='' BSSID='' BAND='' CHANNEL='' WIDTH='' PHY='' RSSI='' NOISE='' LINK=''

# ---------------------------------------------------------------- Wi-Fi radio

# $1: file that receives one line per nearby network:
#     <channel> <band> <width|-> <rssi> <own|other>
mac_wifi() {
  IFACE=$(networksetup -listallhardwareports 2>/dev/null |
    awk '/^Hardware Port: (Wi-Fi|AirPort)/ { getline; print $2; exit }')
  IFACE=${IFACE:-en0}
  local line
  line=$(system_profiler SPAirPortDataType 2>/dev/null | awk -v out="$1" '
    function indent(s) { match(s, /[^ ]/); return RSTART - 1 }
    function value(s) { sub(/^[^:]*:[ ]*/, "", s); return s }
    function header(s) { sub(/^ +/, "", s); sub(/:$/, "", s); return s }
    # "149 (5GHz, 80MHz)" -> CH, BD, WD
    function chan(s) {
      CH = s + 0
      BD = (s ~ /6 ?GHz/) ? "6GHz" : (s ~ /5 ?GHz/) ? "5GHz" : (s ~ /2(\.4)? ?GHz/) ? "2.4GHz" : ""
      WD = match(s, /[0-9]+ ?MHz/) ? substr(s, RSTART, RLENGTH) + 0 : ""
    }
    /^[ \t]*$/ { next }
    {
      i = indent($0)
      if (sect != "" && i <= base) sect = ""
      if ($0 ~ /Current Network Information:$/ && !seen++) { sect = "cur"; base = i; want = 1; next }
      if ($0 ~ /Other Local Wi-Fi Networks:$/) { sect = "oth"; base = i; next }
      if (sect == "cur") {
        if (want) { ssid = header($0); want = 0 }
        else if ($0 ~ /PHY Mode:/) phy = value($0)
        else if ($0 ~ /Channel:/) { chan(value($0)); ch = CH; band = BD; width = WD }
        else if ($0 ~ /Signal \/ Noise:/) { split(value($0), a, "/"); rssi = a[1] + 0; noise = a[2] + 0 }
        else if ($0 ~ /Transmit Rate:/) rate = value($0) + 0
      } else if (sect == "oth") {
        if (i == base + 2) { nname = header($0); nch = "" }
        else if ($0 ~ /Channel:/) { chan(value($0)); nch = CH; nband = BD; nwidth = WD }
        else if ($0 ~ /Signal \/ Noise:/ && nch != "") {
          split(value($0), a, "/")
          own = (ssid != "" && ssid !~ /redacted/ && nname == ssid) ? "own" : "other"
          printf "%s %s %s %d %s\n", nch, nband, (nwidth == "" ? "-" : nwidth), a[1], own > out
        }
      }
    }
    END { printf "%s|%s|%s|%s|%s|%s|%s|%s\n", ssid, band, ch, width, phy, rssi, noise, rate }')
  IFS='|' read -r SSID BAND CHANNEL WIDTH PHY RSSI NOISE LINK <<EOF
$line
EOF
}

# frequency in MHz -> "<band>|<channel>"
freq_to_chan() {
  awk -v f="$1" 'BEGIN {
    f += 0
    if (f >= 5925) printf "6GHz|%d", (f - 5950) / 5
    else if (f >= 5000) printf "5GHz|%d", (f - 5000) / 5
    else if (f == 2484) printf "2.4GHz|14"
    else if (f > 0) printf "2.4GHz|%d", (f - 2407) / 5
  }'
}

linux_wifi() {
  local d freq link tx line
  for d in /sys/class/net/*/wireless; do
    [ -e "$d" ] && { IFACE=$(basename "$(dirname "$d")"); break; }
  done
  [ -n "$IFACE" ] || IFACE=$(iw dev 2>/dev/null | awk '$1 == "Interface" { print $2; exit }')

  if command -v iw >/dev/null 2>&1 && [ -n "$IFACE" ]; then
    link=$(iw dev "$IFACE" link 2>/dev/null)
    BSSID=$(printf '%s\n' "$link" | awk '/^Connected to/ { print $3; exit }')
    SSID=$(printf '%s\n' "$link" | sed -n 's/^[[:space:]]*SSID: //p' | head -1)
    freq=$(printf '%s\n' "$link" | awk '/freq:/ { print int($2); exit }')
    RSSI=$(printf '%s\n' "$link" | awk '/signal:/ { print $2; exit }')
    tx=$(printf '%s\n' "$link" | grep 'tx bitrate:' | head -1)
    LINK=$(printf '%s\n' "$tx" | awk 'NF { printf "%.0f", $3 }')
    WIDTH=$(printf '%s\n' "$tx" | grep -oE '[0-9]+MHz' | head -1 | tr -d 'MHz')
    case "$tx" in
      *EHT*) PHY=802.11be ;; *HE-MCS*) PHY=802.11ax ;; *VHT*) PHY=802.11ac ;; *MCS*) PHY=802.11n ;;
    esac
    NOISE=$(iw dev "$IFACE" survey dump 2>/dev/null |
      awk '/in use/ { u = 1 } u && /noise:/ { print $2; exit }')
  fi

  if [ -z "$SSID" ] && command -v nmcli >/dev/null 2>&1; then
    # yes:5180 MHz:540 Mbit/s:82:Name  (signal is a percentage; convert roughly to dBm)
    line=$(nmcli -t -f ACTIVE,FREQ,RATE,SIGNAL,SSID dev wifi 2>/dev/null | awk -F: '
      $1 == "yes" { s = $0; sub(/^[^:]*:[^:]*:[^:]*:[^:]*:/, "", s); gsub(/\\:/, ":", s)
                    printf "%d|%d|%d|%s", $2, $3, $4 / 2 - 100, s; exit }')
    IFS='|' read -r freq LINK RSSI SSID <<EOF
$line
EOF
  fi
  IFS='|' read -r BAND CHANNEL <<EOF
$(freq_to_chan "${freq:-0}")
EOF

  if command -v nmcli >/dev/null 2>&1; then
    nmcli -t -f ACTIVE,FREQ,CHAN,SIGNAL,SSID dev wifi list 2>/dev/null | awk -F: -v own="$SSID" '
      $1 == "yes" { next }
      { f = $2 + 0; s = $0; sub(/^[^:]*:[^:]*:[^:]*:[^:]*:/, "", s); gsub(/\\:/, ":", s)
        b = f >= 5925 ? "6GHz" : f >= 5000 ? "5GHz" : "2.4GHz"
        printf "%d %s - %d %s\n", $3, b, $4 / 2 - 100, (own != "" && s == own) ? "own" : "other" }' > "$1"
  fi
}

# ---------------------------------------------------------------- network

gateway() {
  if [ "$OS" = mac ]; then route -n get default 2>/dev/null | awk '/gateway:/ { print $2; exit }'
  else ip route 2>/dev/null | awk '/^default/ { print $3; exit }'; fi
}

default_iface() {
  if [ "$OS" = mac ]; then route -n get default 2>/dev/null | awk '/interface:/ { print $2; exit }'
  else ip route 2>/dev/null | awk '/^default/ { for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'; fi
}

# host -> "<avg ms>|<jitter ms (stddev)>|<loss %>"
ping_stats() {
  local out
  out=$(ping -q -c 30 -i 0.2 "$1" 2>&1)
  case "$out" in *"packets transmitted"*) ;; *) out=$(ping -q -c 10 "$1" 2>&1) ;; esac
  printf '%s\n' "$out" | awk '
    /packet loss/ { for (i = 1; i <= NF; i++) if ($i ~ /%,?$/) { loss = $i; sub(/%,?/, "", loss) } }
    /min\/avg\/max/ { split($0, p, "= "); split(p[2], v, "/"); avg = sprintf("%.1f", v[2]); jit = sprintf("%.1f", v[4]) }
    END { if (loss == "") loss = 100; printf "%s|%s|%.0f\n", avg, jit, loss }'
}

json_mbps() {
  printf '%s\n' "$1" | sed -nE 's/.*"'"$2"'"[[:space:]]*:[[:space:]]*([0-9.eE+]+).*/\1/p' | head -1 |
    awk '$1 > 0 { printf "%.0f", $1 / 1e6 }'
}

DOWN='' UP=''
speed_test() {
  local j d u
  if [ "$OS" = mac ] && command -v networkQuality >/dev/null 2>&1; then
    j=$(networkQuality -s -c 2>/dev/null)
    DOWN=$(json_mbps "$j" dl_throughput)
    UP=$(json_mbps "$j" ul_throughput)
  fi
  if [ -z "$DOWN" ] && command -v curl >/dev/null 2>&1; then
    d=$(curl -s -o /dev/null -m 15 -w '%{speed_download}' 'https://speed.cloudflare.com/__down?bytes=100000000')
    u=$(head -c 25000000 /dev/zero |
      curl -s -o /dev/null -m 15 -w '%{speed_upload}' --data-binary @- 'https://speed.cloudflare.com/__up')
    DOWN=$(awk -v b="${d:-0}" 'BEGIN { if (b > 0) printf "%.0f", b * 8 / 1e6 }')
    UP=$(awk -v b="${u:-0}" 'BEGIN { if (b > 0) printf "%.0f", b * 8 / 1e6 }')
  fi
}

signal_label() {
  [ -n "$1" ] || return 0
  if [ "$1" -ge -55 ]; then echo excellent
  elif [ "$1" -ge -65 ]; then echo good
  elif [ "$1" -ge -72 ]; then echo fair
  else echo weak; fi
}

# ---------------------------------------------------------------- one room

survey() {
  local room=$1 phase=$2 slug scan gw r n dif same='' vis='' snr=''
  local r_ms r_j r_loss n_ms n_j n_loss
  mkdir -p "$SCANS" || die "can't write to $DATA"
  [ -f "$CSV" ] || echo "$HEADER" > "$CSV"
  slug=$(printf '%s' "$room" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '-')
  scan="$SCANS/$phase-$slug-$(date +%H%M%S).txt"
  : > "$scan"

  echo "Testing \"$room\" ($phase). Keep still, this takes about a minute." >&2
  say "reading the Wi-Fi radio..."
  if [ "$OS" = mac ]; then mac_wifi "$scan"; else linux_wifi "$scan"; fi
  [ -n "$RSSI" ] || say "warning: couldn't read the Wi-Fi signal. Is Wi-Fi on and connected?"
  dif=$(default_iface)
  if [ -n "$IFACE" ] && [ -n "$dif" ] && [ "$dif" != "$IFACE" ]; then
    say "warning: traffic is going out $dif, not Wi-Fi ($IFACE). Unplug Ethernet / turn off VPN and rerun."
  fi
  if [ -n "$RSSI" ] && [ -n "$NOISE" ] && [ "$NOISE" != 0 ]; then snr=$((RSSI - NOISE)); fi

  gw=$(gateway)
  r='||'
  if [ -n "$gw" ]; then say "pinging the router ($gw)..."; r=$(ping_stats "$gw"); fi
  say "pinging the internet (1.1.1.1)..."
  n=$(ping_stats 1.1.1.1)
  say "speed test, download then upload (~30s)..."
  speed_test
  IFS='|' read -r r_ms r_j r_loss <<EOF
$r
EOF
  IFS='|' read -r n_ms n_j n_loss <<EOF
$n
EOF

  if [ -s "$scan" ]; then
    same=$(awk -v c="$CHANNEL" -v b="$BAND" '$1 == c && $2 == b && $5 == "other"' "$scan" | wc -l | tr -d ' ')
    vis=$(awk '$5 == "other"' "$scan" | wc -l | tr -d ' ')
  fi

  printf '%s\n' "$(date +%Y-%m-%dT%H:%M:%S),$phase,$room,$OS,$(clean "$SSID"),$(clean "$BSSID"),$BAND,$CHANNEL,$WIDTH,$(clean "$PHY"),$RSSI,$NOISE,$snr,$LINK,$r_ms,$r_j,$r_loss,$n_ms,$n_j,$n_loss,$DOWN,$UP,$same,$vis" >> "$CSV"

  echo
  echo "$room ($phase)"
  printf '  %-9s %s\n' "Wi-Fi" "${SSID:-?} on ${BAND:-?} channel ${CHANNEL:-?}${WIDTH:+, $WIDTH MHz wide}${PHY:+, $PHY}"
  if [ -n "$RSSI" ]; then
    printf '  %-9s %s\n' "Signal" "$RSSI dBm ($(signal_label "$RSSI"))${NOISE:+, noise $NOISE dBm}${snr:+, SNR $snr dB}"
  else
    printf '  %-9s %s\n' "Signal" "couldn't read it"
  fi
  printf '  %-9s %s\n' "Link" "${LINK:-?} Mbps"
  if [ "$r_loss" = 100 ]; then
    printf '  %-9s %s\n' "Router" "no reply to ping (some routers ignore it)"
  else
    printf '  %-9s %s\n' "Router" "${r_ms:-?} ms, jitter ${r_j:-?} ms, ${r_loss:-?}% loss"
  fi
  printf '  %-9s %s\n' "Internet" "${n_ms:-?} ms, jitter ${n_j:-?} ms, ${n_loss:-?}% loss"
  printf '  %-9s %s\n' "Speed" "${DOWN:-?} down / ${UP:-?} up Mbps"
  [ -n "$vis" ] && printf '  %-9s %s\n' "Nearby" "$vis other networks visible, $same on your channel"
  echo
  echo "Saved. Next room: bash $0 <room>    When done: bash $0 report"
}

# ---------------------------------------------------------------- report

report_tables() {
  awk -F, '
    function add(k, p, m, v) { if (v != "") { S[k, p, m] += v; N[k, p, m]++ } }
    function avg(k, p, m) { return N[k, p, m] ? S[k, p, m] / N[k, p, m] : "" }
    function f0(x) { return x == "" ? "-" : sprintf("%.0f", x) }
    function commas(n,   s) {
      s = sprintf("%.0f", n) "."
      while (match(s, /[0-9][0-9][0-9][0-9][,.]/)) s = substr(s, 1, RSTART) "," substr(s, RSTART + 1)
      return substr(s, 1, length(s) - 1)
    }
    function row(a, b, c, d, e, f, g, h, i) {
      printf "%-16s %6s %5s %5s %5s %5s %6s %5s  %s\n", a, b, c, d, e, f, g, h, i
    }
    function table(p,   i, k) {
      print ""
      print toupper(p) " (rooms tested more than once are averaged)"
      row("Room", "Signal", "Link", "Down", "Up", "Ping", "Jitter", "Loss", "Band")
      for (i = 1; i <= nrooms; i++) {
        k = order[i]
        if (!N[k, p, "runs"]) continue
        row(substr(name[k], 1, 16), f0(avg(k, p, "rssi")), f0(avg(k, p, "link")), f0(avg(k, p, "down")),
            f0(avg(k, p, "up")), f0(avg(k, p, "rms")), f0(avg(k, p, "rj")), f0(avg(k, p, "rloss")) "%", L[k, p])
      }
      print "signal in dBm (closer to 0 is better), link/down/up in Mbps, ping/jitter/loss to the router"
    }
    NR == 1 { for (i = 1; i <= NF; i++) c[$i] = i; next }
    {
      k = tolower($(c["room"])); p = $(c["phase"])
      if (!(k in name)) { name[k] = $(c["room"]); order[++nrooms] = k }
      has[p] = 1
      N[k, p, "runs"]++
      add(k, p, "rssi", $(c["rssi_dbm"])); add(k, p, "link", $(c["link_mbps"]))
      add(k, p, "down", $(c["down_mbps"])); add(k, p, "up", $(c["up_mbps"]))
      add(k, p, "rms", $(c["router_ms"])); add(k, p, "rj", $(c["router_jitter_ms"]))
      add(k, p, "rloss", $(c["router_loss_pct"])); add(k, p, "nloss", $(c["internet_loss_pct"]))
      if ($(c["channel"]) != "") L[k, p] = $(c["band"]) " ch" $(c["channel"])
    }
    END {
      if (!nrooms) { print "No results yet."; exit }
      if (has["before"]) table("before")
      if (has["after"]) table("after")

      if (has["before"] && has["after"]) {
        print ""
        print "BEFORE -> AFTER, download Mbps"
        printf "    %-16s %7s %7s %8s   %s\n", "Room", "Before", "After", "Change", "Signal dBm"
        for (i = 1; i <= nrooms; i++) {
          k = order[i]; b = avg(k, "before", "down"); a = avg(k, "after", "down")
          if (b == "" || a == "" || b == 0) continue
          ch = (a - b) / b * 100
          tb += b; ta += a; nb++
          printf "%s  %-16s %7s %7s %7s%%   %s -> %s\n", (ch >= 0 ? "🟢" : "🔴"), substr(name[k], 1, 16),
            commas(b), commas(a), sprintf("%+.0f", ch), f0(avg(k, "before", "rssi")), f0(avg(k, "after", "rssi"))
        }
        if (nb) printf "    %-16s %7s %7s %7s%%\n", "All " nb " rooms", commas(tb), commas(ta), sprintf("%+.0f", (ta - tb) / tb * 100)
      }

      print ""
      print "WEAK SPOTS (latest test of each room)"
      for (i = 1; i <= nrooms; i++) {
        k = order[i]; p = N[k, "after", "runs"] ? "after" : "before"
        msg = ""
        r = avg(k, p, "rssi"); if (r != "" && r < -70) msg = msg sprintf(", weak signal (%.0f dBm)", r)
        r = avg(k, p, "link"); if (r != "" && r < 100) msg = msg sprintf(", slow link (%.0f Mbps)", r)
        r = avg(k, p, "rloss")
        if (r != "" && r >= 100 && avg(k, p, "nloss") < 100) msg = msg ", router ignores ping (ignore ping columns)"
        else if (r != "" && r >= 2) msg = msg sprintf(", drops packets (%.0f%% to the router)", r)
        r = avg(k, p, "rj"); if (r != "" && r > 15) msg = msg sprintf(", laggy (jitter %.0f ms)", r)
        if (L[k, p] ~ /^2\.4GHz/) msg = msg ", on 2.4 GHz"
        if (msg != "") { printf "  %s: %s\n", name[k], substr(msg, 3); weak++ }
      }
      if (!weak) print "  none"
    }' "$CSV"
}

report_neighbors() {
  ls "$SCANS"/*.txt >/dev/null 2>&1 || return 0
  echo
  echo "NEARBY NETWORKS (most seen at once per channel, strongest signal in dBm)"
  awk '
    { k = $2 " " $1; seen[k] = 1 }
    $5 == "other" { n[FILENAME, k]++; files[FILENAME] = 1
                    if (!(k in best) || $4 > best[k]) best[k] = $4 }
    $5 == "own" { if (!(k in mine) || $4 > mine[k]) mine[k] = $4 }
    END {
      for (k in seen) {
        mx = 0; for (f in files) if (n[f, k] > mx) mx = n[f, k]
        split(k, a, " ")
        printf "%s %d %d %s %s\n", a[1], a[2], mx, (k in best) ? best[k] : "", (k in mine) ? mine[k] : ""
      }
    }' "$SCANS"/*.txt | sort -k1,1 -k2,2n | awk '
    { printf "  %-7s ch %-4s %2d neighbors%s%s\n", $1, $2, $3,
        ($4 != "" ? sprintf(", strongest %s", $4) : ""),
        ($5 != "" ? sprintf("   <- your network also broadcasts here (%s)", $5) : "") }'
  echo "  your devices connected on: $(awk -F, 'NR > 1 && $8 != "" { print $7 " ch" $8 }' "$CSV" | sort -u | paste -sd, - | sed 's/,/, /g')"
}

report() {
  [ -f "$CSV" ] || die "no results yet. Run: bash $0 <room name>"
  local out="$DATA/for-claude.txt"
  {
    report_tables
    report_neighbors
  } > "$DATA/report.txt"
  cat "$DATA/report.txt"
  {
    echo "Wi-Fi survey results. Find the problems and tell me exactly what to change."
    cat "$DATA/report.txt"
    echo
    echo "--- results.csv ---"
    cat "$CSV"
    echo
    echo "--- about the house (fill in) ---"
    echo "Router / mesh make and model:"
    echo "Where the router sits (and any mesh nodes or extenders):"
    echo "Internet plan speed:"
    echo "Rooms that matter most:"
  } > "$out"
  echo
  if command -v pbcopy >/dev/null 2>&1 && pbcopy < "$out"; then
    echo "Copied to the clipboard. Paste it into Claude and fill in the router questions at the bottom."
  elif command -v wl-copy >/dev/null 2>&1 && wl-copy < "$out"; then
    echo "Copied to the clipboard. Paste it into Claude and fill in the router questions at the bottom."
  else
    echo "For Claude: paste the contents of $out"
  fi
}

# ---------------------------------------------------------------- main

main() {
  local phase=before room='' a
  [ $# -gt 0 ] || usage 1
  case "$1" in
    report) report; return ;;
    -h | --help | help) usage 0 ;;
  esac
  for a in "$@"; do
    case "$a" in
      -a | --after) phase=after ;;
      --before) phase=before ;;
      -*) die "unknown option $a" ;;
      *) room="${room:+$room }$a" ;;
    esac
  done
  room=$(clean "$room")
  [ -n "$room" ] || usage 1
  survey "$room" "$phase"
}

main "$@"
