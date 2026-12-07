#!/usr/bin/env bash
# Minecraft-Crossplay einrichten: Geyser + Floodgate auf dem Paper-Server, damit Bedrock-Spieler (Switch, Handy, Konsole) mit PC-Spielern (Java) zusammen spielen.
#
#   curl -fsSL https://raw.githubusercontent.com/Tenktv/Klaus/main/server/mc-crossplay.sh | sudo bash
#   (oder: sudo bash mc-crossplay.sh)
#
# Als root ausfuehren. Idempotent (nochmal ausfuehren = aktualisieren). Was passiert:
#   1. Geyser-Spigot und Floodgate von der offiziellen GeyserMC-Download-API holen, SHA-256 gegen die API pruefen
#   2. in /opt/minecraft/plugins legen (alte Dateien als .bak sichern), Besitzer wie der Ordner
#   3. UDP 19132 in ufw freigeben (falls ufw aktiv)
#   4. Server neu starten, warten bis Geyser seine Config angelegt hat, dort auth-type: floodgate setzen, nochmal starten
#   5. pruefen, dass UDP 19132 lauscht; sonst ALLES zurueckrollen und melden
#   6. Ergebnis per Telegram an Nikola (Token aus der .env von Klaus, wird nie ausgegeben)
# Spieler online: wartet bis zu MC_WARTE_MAX Sekunden (Standard 1800) auf einen leeren Server, sonst Abbruch ohne Aenderung.
# Keine Geheimnisse in dieser Datei. IONOS-Firewall (Cloud-Panel) muss UDP 19132 separat erlauben - das kann ein Skript auf dem Server nicht.
set -Eeuo pipefail

MC_DIR="${MC_DIR:-/opt/minecraft}"
MC_DIENST="${MC_DIENST:-minecraft}"
API="${GEYSER_API:-https://download.geysermc.org/v2/projects}"
KLAUS_ENV="${KLAUS_ENV:-/home/klaus/klaus/.env}"
TG_API="${TG_API:-https://api.telegram.org}"
PORT="${BEDROCK_PORT:-19132}"
JAVA_PORT="${JAVA_PORT:-25565}"
WARTE_MAX="${MC_WARTE_MAX:-1800}"
START_MAX="${MC_START_MAX:-180}"
PLUGINS="$MC_DIR/plugins"
ARBEIT="$(mktemp -d)"
GESICHERT=()
NEU_DATEIEN=()
ZUSTAND="start"

meldung() { echo "[mc-crossplay] $*"; }

telegram() {   # Text per Telegram an Nikola; Fehler hier duerfen nichts abbrechen
  [ -r "$KLAUS_ENV" ] || return 0
  local tok nutzer
  tok="$(grep -E '^TELEGRAM_TOKEN=' "$KLAUS_ENV" | head -1 | cut -d= -f2- | tr -d "\"' \r")" || true
  nutzer="$(grep -E '^TELEGRAM_NUTZER=' "$KLAUS_ENV" | head -1 | cut -d= -f2- | tr -d "\"' \r")" || true
  [ -n "$tok" ] && [ -n "$nutzer" ] || return 0
  curl -fsS -m 20 -o /dev/null --data-urlencode "chat_id=$nutzer" --data-urlencode "text=$1" "$TG_API/bot$tok/sendMessage" || true
}

aufraeumen() { rm -rf "$ARBEIT"; }

zurueckrollen() {
  meldung "Rollback: stelle den alten Stand der Plugins wieder her."
  for f in "${NEU_DATEIEN[@]:-}"; do
    [ -n "$f" ] || continue
    if [ -e "$f.bak" ]; then mv -f "$f.bak" "$f"; else rm -f "$f"; fi
  done
  for alt in "${GESICHERT[@]:-}"; do [ -n "$alt" ] && [ -e "$alt.bak" ] && mv -f "$alt.bak" "$alt"; done
  systemctl restart "$MC_DIENST" || true
}

fehler() {
  local code=$?
  meldung "FEHLER in Schritt '$ZUSTAND' (Code $code)."
  if [ "$ZUSTAND" = "installieren" ] || [ "$ZUSTAND" = "nach-installation" ]; then zurueckrollen; fi
  telegram "❌ Minecraft-Crossplay: Einrichtung fehlgeschlagen im Schritt '$ZUSTAND'. Der Server läuft mit dem alten Stand weiter (Rollback, falls schon etwas geändert war). Details: journalctl -u $MC_DIENST"
  aufraeumen
  exit "$code"
}
trap fehler ERR
trap aufraeumen EXIT

[ "$(id -u)" = 0 ] || { echo "Bitte als root ausfuehren (sudo)."; exit 1; }
[ -d "$MC_DIR" ] || { echo "$MC_DIR gefunden? Nein - kein Minecraft-Server hier."; exit 1; }
for b in curl python3 sha256sum systemctl ss; do command -v "$b" >/dev/null || { echo "Werkzeug fehlt: $b"; exit 1; }; done
BESITZER="$(stat -c '%u:%g' "$MC_DIR")"
[ -d "$PLUGINS" ] || { mkdir -p "$PLUGINS"; chown "$BESITZER" "$PLUGINS"; }

# --- 1. Download + Pruefsumme --------------------------------------------------------------------------------------------------
ZUSTAND="download"
holen() {   # $1 = projekt (geyser|floodgate)  ->  schreibt $ARBEIT/$1.jar
  local p="$1" json name sha
  json="$(curl -fsS -m 60 "$API/$p/versions/latest/builds/latest")"
  read -r name sha < <(printf '%s' "$json" | python3 -c 'import json,sys; d=json.load(sys.stdin)["downloads"]["spigot"]; print(d["name"], d["sha256"])')
  [ -n "$name" ] && [ -n "$sha" ] || { echo "Antwort der Download-API unbrauchbar ($p)"; return 1; }
  curl -fsS -m 300 -o "$ARBEIT/$p.jar" "$API/$p/versions/latest/builds/latest/downloads/spigot"
  [ "$(sha256sum "$ARBEIT/$p.jar" | cut -d' ' -f1)" = "$sha" ] || { echo "Pruefsumme von $p stimmt NICHT - Abbruch, nichts veraendert."; return 1; }
  [ "$(stat -c %s "$ARBEIT/$p.jar")" -gt 100000 ] || { echo "$p.jar verdaechtig klein"; return 1; }
  python3 -c 'import sys,zipfile; zipfile.ZipFile(sys.argv[1]).testzip()' "$ARBEIT/$p.jar" || { echo "$p.jar ist kein gueltiges Archiv"; return 1; }
  ZIELNAME["$p"]="$name"
  meldung "$p: $name (SHA-256 ok)"
}
declare -A ZIELNAME
holen geyser
holen floodgate

# --- 2. Auf leeren Server warten ---------------------------------------------------------------------------------------------
ZUSTAND="warten"
spieler_online() { ss -Htn state established "( sport = :$JAVA_PORT )" 2>/dev/null | wc -l; }
waited=0
while [ "$(spieler_online)" -gt 0 ]; do
  [ "$waited" -ge "$WARTE_MAX" ] && { meldung "Spieler sind noch online - Abbruch ohne Aenderung."; telegram "⏸ Minecraft-Crossplay: Es waren die ganze Zeit Spieler online, ich habe nichts geändert. Starte das Skript später nochmal."; exit 0; }
  meldung "Spieler online ($(spieler_online)) - warte ..."; sleep 60; waited=$((waited + 60))
done

# --- 3. Installieren ------------------------------------------------------------------------------------------------------------
ZUSTAND="installieren"
for p in geyser floodgate; do
  ziel="$PLUGINS/${ZIELNAME[$p]}"
  # alte Version dieses Plugins (andere Dateinamen) sichern und entfernen
  for alt in "$PLUGINS"/*"${p^}"*.jar "$PLUGINS"/*"$p"*.jar; do
    [ -e "$alt" ] || continue
    [ "$alt" = "$ziel" ] && continue
    mv -f "$alt" "$alt.bak"; GESICHERT+=("$alt")
  done
  [ -e "$ziel" ] && cp -f "$ziel" "$ziel.bak"
  install -m 644 -o "${BESITZER%%:*}" -g "${BESITZER##*:}" "$ARBEIT/$p.jar" "$ziel"
  NEU_DATEIEN+=("$ziel")
done
ZUSTAND="nach-installation"

# --- 4. Firewall ---------------------------------------------------------------------------------------------------------------
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -qi "Status: active"; then
  ufw allow "$PORT/udp" comment 'Minecraft Bedrock (Geyser)' >/dev/null
  meldung "ufw: UDP $PORT freigegeben."
else
  meldung "ufw nicht aktiv - uebersprungen."
fi

# --- 5. Erster Start: Geyser legt seine Config an -------------------------------------------------------------------------------
CFG="$PLUGINS/Geyser-Spigot/config.yml"
systemctl restart "$MC_DIENST"
t=0
while [ ! -s "$CFG" ]; do
  [ "$t" -ge "$START_MAX" ] && { meldung "Geyser hat keine Config angelegt."; false; }
  sleep 3; t=$((t + 3))
done
# auth-type: floodgate (Spieler ohne Java-Konto, Anmeldung ueber Microsoft). Nur diese eine Zeile aendern.
if grep -qE '^[[:space:]]*auth-type:' "$CFG"; then
  sed -i -E 's/^([[:space:]]*auth-type:)[[:space:]]*.*/\1 floodgate/' "$CFG"
else
  meldung "auth-type nicht in der Config gefunden."; false
fi
grep -qE '^[[:space:]]*auth-type:[[:space:]]*floodgate' "$CFG"
chown "$BESITZER" "$CFG" 2>/dev/null || true

# --- 6. Zweiter Start und Pruefung ---------------------------------------------------------------------------------------------
systemctl restart "$MC_DIENST"
t=0
until ss -Huln "( sport = :$PORT )" 2>/dev/null | grep -q .; do
  [ "$t" -ge "$START_MAX" ] && { meldung "UDP $PORT lauscht nicht - Rollback."; false; }
  sleep 3; t=$((t + 3))
done
ZUSTAND="fertig"
meldung "Fertig: UDP $PORT lauscht."
telegram "✅ Minecraft-Crossplay ist an.
• Geyser + Floodgate sind installiert, Bedrock-Port UDP $PORT lauscht.
• PC-Spieler: wie bisher. Bedrock-Spieler (Switch, Handy, Konsole): Serveradresse + Port $PORT.
• Wichtig: In der IONOS-Firewall (Cloud-Panel) UDP $PORT erlauben, sonst kommt die Switch nicht durch.
• Switch: kann keine eigene Adresse eintippen – DNS-Trick über BedrockConnect (Anleitung im Repo: server/README.md).
• Bedrock-Spieler erscheinen mit Punkt vor dem Namen."
