# Automatische Backups auf die Zentrale (Ordner „Backup“) und Speicherwarnung (wird von run.sh eingebunden).
#  - Home Assistant: das neueste große Backup aus /backup wird kopiert, die ältesten werden überschrieben (löschen).
#  - SecuriPi: einmal täglich per SSH (eigener Schlüssel, auf dem SecuriPi nur für genau diesen Backup-Befehl erlaubt).
# Nur Dateien mit den eigenen Namen (HA-Backup-*.tar, SecuriPi-*.tar.gz) werden angefasst, nie andere Dateien im Ordner.

BSTATE=/data/backup_state.json
BKEY=/data/backup_ssh_key
BKH=/data/backup_known_hosts
BEHALTEN=$(jq -r '.backup_behalten // 3' "$OPT"); [[ "$BEHALTEN" =~ ^[0-9]+$ ]] && [ "$BEHALTEN" -ge 1 ] || BEHALTEN=3
SECURIPI_HOST=$(jq -r '.securipi_host // ""' "$OPT")
SECURIPI_USER=$(jq -r '.securipi_user // "securipi"' "$OPT")
[ -f "$BSTATE" ] || echo '{}' > "$BSTATE"

bstate_get() { jq -r --arg k "$1" '.[$k] // empty' "$BSTATE"; }
bstate_set() {   # SCHLÜSSEL WERT
    ( flock 8; jq --arg k "$1" --arg v "$2" '.[$k] = $v' "$BSTATE" > "$BSTATE.neu" && mv "$BSTATE.neu" "$BSTATE" ) 8>"$BSTATE.lock"
}
heute() { TZ=Europe/Berlin date +%F; }

# Nur die neuesten $BEHALTEN Dateien eines Musters behalten
backup_aufraeumen() {   # ORDNER MUSTER
    local f
    while IFS= read -r f; do rm -f -- "$f"; done < <(find "$1" -maxdepth 1 -type f -name "$2" -printf '%T@ %p\n' 2>/dev/null | sort -rn | tail -n +$((BEHALTEN + 1)) | cut -d' ' -f2-)
}

backup_fehler() {   # TEXT – höchstens einmal pro Tag melden
    echo "[dateien] Backup-Fehler: $1"
    [ "$(bstate_get fehler_tag)" = "$(heute)" ] && return
    bstate_set fehler_tag "$(heute)"
    push "Dateien: Backup fehlgeschlagen" "$1"
}

backup_melden() {
    local ha sp anz gb stand=ok jetzt
    ha=$(bstate_get ha_zeit); sp=$(bstate_get sp_zeit); jetzt=$(date +%s)
    anz=$(find "$MNT/Backup/Home-Assistant" "$MNT/Backup/SecuriPi" -type f \( -name 'HA-Backup-*.tar' -o -name 'SecuriPi-*.tar.gz' \) 2>/dev/null | wc -l)
    gb=$(find "$MNT/Backup/Home-Assistant" "$MNT/Backup/SecuriPi" -type f \( -name 'HA-Backup-*.tar' -o -name 'SecuriPi-*.tar.gz' \) -printf '%s\n' 2>/dev/null | awk '{s+=$1} END {printf "%.1f", s/1e9}')
    { [ -n "$ha" ] && [ $((jetzt - ha)) -lt 259200 ]; } || stand=veraltet
    { [ -z "$SECURIPI_HOST" ] || { [ -n "$sp" ] && [ $((jetzt - sp)) -lt 259200 ]; }; } || stand=veraltet
    ha_post states/sensor.dateien_backup "$(jq -n --arg s "$stand" --arg ha "${ha:-}" --arg sp "${sp:-}" --argjson n "${anz:-0}" --arg gb "${gb:-0}" --argjson b "$BEHALTEN" '{
        state: $s, attributes: {friendly_name: "Dateien: Backups", icon: "mdi:backup-restore",
            ha_letztes: (if $ha != "" then ($ha | tonumber | strftime("%Y-%m-%dT%H:%M:%SZ")) else null end),
            securipi_letztes: (if $sp != "" then ($sp | tonumber | strftime("%Y-%m-%dT%H:%M:%SZ")) else null end),
            dateien: $n, gb: ($gb | tonumber), behalten_je_art: $b}}')"
}

backup_ha_kopieren() {
    [ -d /backup ] && mountpoint -q "$MNT" || return 0
    local neu slug mtime groesse frei ziel dir="$MNT/Backup/Home-Assistant"
    # neuestes großes Backup (kleine Teil-Backups einzelner Add-ons werden übersprungen)
    neu=$(find /backup -maxdepth 1 -type f -name '*.tar' -size +100M -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)
    [ -n "$neu" ] || return 0
    slug=$(basename "$neu" .tar)
    [ "$(bstate_get ha_slug)" = "$slug" ] && return 0
    mtime=$(stat -c %Y "$neu")
    [ $(( $(date +%s) - mtime )) -gt 180 ] || return 0   # noch im Schreiben
    groesse=$(stat -c %s "$neu")
    mkdir -p "$dir" || { backup_fehler "Der Ordner „Backup“ auf der Zentrale lässt sich nicht beschreiben."; return 0; }
    frei=$(df -B1 --output=avail "$MNT" | tail -1)
    # Platz: das neue Backup braucht Platz, bevor das älteste gelöscht wird (kleiner Puffer von 1 GB)
    # Wird es eng, werden die ältesten Kopien früher gelöscht (die neueste Kopie bleibt immer)
    local aelteste
    while [ "$frei" -lt $((groesse + 536870912)) ] && [ "$(find "$dir" -maxdepth 1 -type f -name 'HA-Backup-*.tar' | wc -l)" -ge 2 ]; do
        aelteste=$(find "$dir" -maxdepth 1 -type f -name 'HA-Backup-*.tar' -printf '%T@ %p\n' | sort -n | head -1 | cut -d' ' -f2-)
        rm -f -- "$aelteste"; frei=$(df -B1 --output=avail "$MNT" | tail -1)
    done
    if [ "$frei" -lt $((groesse + 536870912)) ]; then backup_fehler "Auf der Zentrale ist zu wenig Platz für das Home-Assistant-Backup ($((groesse / 1000000)) MB)."; return 0; fi
    ziel="$dir/HA-Backup-$(TZ=Europe/Berlin date -d "@$mtime" +%Y-%m-%d_%H-%M).tar"
    if cp -- "$neu" "$ziel.tmp" && [ "$(stat -c %s "$ziel.tmp")" = "$groesse" ] && mv -f -- "$ziel.tmp" "$ziel"; then
        bstate_set ha_slug "$slug"; bstate_set ha_zeit "$(date +%s)"
        backup_aufraeumen "$dir" 'HA-Backup-*.tar'
        echo "[dateien] Home-Assistant-Backup kopiert: $(basename "$ziel") ($((groesse / 1000000)) MB)."
        logbuch "Home-Assistant-Backup auf die Zentrale kopiert ($((groesse / 1000000)) MB)"
        backup_melden
    else
        rm -f -- "$ziel.tmp"
        backup_fehler "Das Home-Assistant-Backup ließ sich nicht auf die Zentrale kopieren."
    fi
}

backup_securipi() {
    [ -n "$SECURIPI_HOST" ] && mountpoint -q "$MNT" && [ -f "$BKEY" ] || return 0
    local tag dir="$MNT/Backup/SecuriPi" tmp ziel groesse
    tag=$(heute)
    [ "$(bstate_get sp_tag)" = "$tag" ] && return 0
    mkdir -p "$dir" || { backup_fehler "Der Ordner „Backup“ auf der Zentrale lässt sich nicht beschreiben."; return 0; }
    tmp="$dir/.SecuriPi-$tag.tmp"; ziel="$dir/SecuriPi-$tag.tar.gz"
    # Der SecuriPi erlaubt diesem Schlüssel nur den Backup-Befehl (tar der Panel-Dateien); „file changed“-Warnungen (tar Exit 1) sind normal
    timeout 300 ssh -i "$BKEY" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$BKH" \
        -o ConnectTimeout=15 "$SECURIPI_USER@$SECURIPI_HOST" backup > "$tmp" 2>/tmp/bk_ssh.err
    groesse=$(stat -c %s "$tmp" 2>/dev/null || echo 0)
    if [ "$groesse" -gt 100000 ] && tar -tzf "$tmp" >/dev/null 2>&1 && mv -f -- "$tmp" "$ziel"; then
        bstate_set sp_tag "$tag"; bstate_set sp_zeit "$(date +%s)"
        backup_aufraeumen "$dir" 'SecuriPi-*.tar.gz'
        echo "[dateien] SecuriPi-Backup gespeichert: $(basename "$ziel") ($((groesse / 1000)) kB)."
        logbuch "SecuriPi-Backup auf die Zentrale gespeichert ($((groesse / 1000)) kB)"
        backup_melden
    else
        rm -f -- "$tmp"
        backup_fehler "Das SecuriPi-Backup ist fehlgeschlagen ($(head -c 120 /tmp/bk_ssh.err | tr '\n' ' '))."
    fi
}

# SSH-Schlüssel für das SecuriPi-Backup einmalig erzeugen; der öffentliche Teil steht im Protokoll
backup_schluessel() {
    [ -n "$SECURIPI_HOST" ] || return 0
    [ -f "$BKEY" ] || { ssh-keygen -q -t ed25519 -N "" -C "dateien-addon-backup" -f "$BKEY" && chmod 600 "$BKEY"; }
    echo "[dateien] Backup-Schlüssel (öffentlich): $(cat "$BKEY.pub")"
    ha_post states/sensor.dateien_backup_schluessel "$(jq -n --arg k "$(cat "$BKEY.pub")" '{state: "bereit", attributes: {friendly_name: "Dateien: Backup-Schlüssel (öffentlich)", icon: "mdi:key", oeffentlich: $k}}')"
}

backup_schleife() {
    sleep 90
    backup_schluessel
    backup_melden
    while true; do
        backup_ha_kopieren
        # SecuriPi einmal täglich, erst nach 03:30 (nach dem nächtlichen Home-Assistant-Backup)
        [ $((10#$(TZ=Europe/Berlin date +%H%M))) -ge 330 ] && backup_securipi
        sleep 1800
    done
}

backup_jetzt() {   # {"aktion":"backup_jetzt"}: beide Backups sofort, im Hintergrund
    bstate_set sp_tag ""; bstate_set ha_slug ""
    ( backup_ha_kopieren; backup_securipi ) &
}

# Speicherwarnung: Push ab 85 % belegt, wieder scharf unter 80 %
SWARN=/data/speicherwarnung.json
[ -f "$SWARN" ] || echo '{}' > "$SWARN"
speicher_warnen() {   # TITEL BELEGT TOTAL AVAIL
    local titel=$1 used=$2 total=$3 avail=$4 proz gew
    proz=$(( used * 100 / total ))
    gew=$(jq -r --arg t "$titel" '.[$t] // false' "$SWARN")
    if [ "$proz" -ge 85 ] && [ "$gew" != true ]; then
        jq --arg t "$titel" '.[$t] = true' "$SWARN" > "$SWARN.neu" && mv "$SWARN.neu" "$SWARN"
        push "Dateien: $titel fast voll" "$titel ist zu $proz % belegt, noch $((avail / 1000000000)) GB frei. Bitte aufräumen (Papierkorb leeren, Altes löschen)."
        logbuch "$titel zu $proz % belegt (Warnung)"
    elif [ "$proz" -lt 80 ] && [ "$gew" = true ]; then
        jq --arg t "$titel" '.[$t] = false' "$SWARN" > "$SWARN.neu" && mv "$SWARN.neu" "$SWARN"
    fi
}
