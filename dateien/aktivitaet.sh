# Logbuch, Wochenzahlen und Papierkorb für den Datei-Manager (wird von run.sh eingebunden).
# Quelle ist das Aktivitätsprotokoll von Quantum (Tabelle activity_log, nur lesend geöffnet).

FBDB=/data/quantum/filebrowser.sqlite
LETZTE_ID=/data/aktivitaet_letzte_id
WOCHE=/data/woche.json
PAPIERKORB_DIR="Papierkorb"
PAPIERKORB_TAGE=7

silent_an() {
    curl -s -m 5 -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" "$HA/states/input_boolean.silent_modus" | jq -e '.state == "on"' >/dev/null 2>&1
}

# Jede Aktion wird ein neuer Zustand von sensor.dateien_letzte_aktion (mit Uhrzeit, damit auch
# gleiche Aktionen nacheinander einzeln und nicht doppelt im HA-Logbuch erscheinen)
logbuch() {
    ha_post states/sensor.dateien_letzte_aktion "$(jq -n --arg m "${1:0:230}" --arg z "$(TZ=Europe/Berlin date +%H:%M:%S)" \
        --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{state: ($z + " · " + $m), attributes: {friendly_name: "Dateien", icon: "mdi:history", zeit: $t}}')"
}

# Zähler der laufenden Kalenderwoche (Montag–Sonntag)
woche_zaehlen() {
    local feld=$1 anzahl=${2:-1} kw
    kw=$(date +%G-W%V)
    (
        flock 9
        [ -f "$WOCHE" ] || echo '{}' > "$WOCHE"
        jq --arg kw "$kw" --arg f "$feld" --argjson n "$anzahl" '
            (if .woche != $kw then {woche: $kw, hochgeladen: 0, heruntergeladen: 0, geloescht: 0, verschoben: 0, anmeldungen: 0, fehlversuche: 0} else . end)
            | .[$f] = ((.[$f] // 0) + $n)' "$WOCHE" > "$WOCHE.neu" && mv "$WOCHE.neu" "$WOCHE"
    ) 9>"$LOCK"
}

woche_melden() {
    local kw
    kw=$(date +%G-W%V)
    [ -f "$WOCHE" ] || echo '{}' > "$WOCHE"
    ha_post states/sensor.dateien_woche "$(jq --arg kw "$kw" '
        (if .woche != $kw then {woche: $kw, hochgeladen: 0, heruntergeladen: 0, geloescht: 0, verschoben: 0, anmeldungen: 0, fehlversuche: 0} else . end)
        | {state: ((.hochgeladen // 0) + (.heruntergeladen // 0) + (.geloescht // 0) + (.verschoben // 0)),
           attributes: (. + {friendly_name: "Dateien: Aktionen diese Woche", icon: "mdi:calendar-week", unit_of_measurement: "Aktionen"})}' "$WOCHE")"
}

pfade() { jq -r '[(.details | fromjson? | .paths // empty)[]?] as $p | if ($p|length) > 0 then ($p | map(ltrimstr("/")) | .[0:3] | join(", ")) + (if ($p|length) > 3 then " und \(($p|length) - 3) weitere" else "" end) else (.path // "" | ltrimstr("/")) end'; }

aktivitaet_pruefen() {
    [ -f "$FBDB" ] || return
    local letzte zeilen
    letzte=$(cat "$LETZTE_ID" 2>/dev/null || echo "")
    if ! [[ "$letzte" =~ ^[0-9]+$ ]]; then
        # Erststart: nur neue Einträge melden
        letzte=$(sqlite3 -readonly "$FBDB" 'select coalesce(max(id),0) from activity_log' 2>/dev/null || echo 0)
        echo "$letzte" > "$LETZTE_ID"
        return
    fi
    zeilen=$(sqlite3 -readonly -json "$FBDB" "select a.id, a.created_at, coalesce(u.username, '?') as benutzer, a.event_type as typ,
        coalesce(a.path,'') as path, coalesce(a.target_path,'') as target, coalesce(a.details,'{}') as details, a.success,
        coalesce(a.source,'') as quelle
        from activity_log a left join users u on u.user_id = a.user_id where a.id > $letzte order by a.id limit 200" 2>/dev/null)
    [ -n "$zeilen" ] || return
    local zeile id benutzer typ was ziel n
    declare -A gast_hoch=()
    while IFS= read -r zeile; do
        id=$(jq -r .id <<<"$zeile"); benutzer=$(jq -r .benutzer <<<"$zeile"); typ=$(jq -r .typ <<<"$zeile")
        was=$(pfade <<<"$zeile"); ziel=$(jq -r '.target | ltrimstr("/")' <<<"$zeile")
        n=$(jq -r '(.details | fromjson? | .fileCount) // 1' <<<"$zeile")
        # auf dem zweiten Stick den Namen des Speichers voranstellen
        if [ "$(jq -r .quelle <<<"$zeile")" = "Speicher" ]; then was="Speicher/$was"; [ -n "$ziel" ] && ziel="Speicher/$ziel"; fi
        case "$typ" in
            login)       logbuch "$benutzer hat sich angemeldet"; woche_zaehlen anmeldungen ;;
            logout)      ;;
            upload)      logbuch "$benutzer hat „$was“ hochgeladen"; woche_zaehlen hochgeladen
                         jq -e --arg b "$benutzer" 'any(.[]; .benutzer == $b)' "$GAESTE" >/dev/null 2>&1 && gast_hoch[$benutzer]=$(( ${gast_hoch[$benutzer]:-0} + 1 )) ;;
            download)    logbuch "$benutzer hat „$was“ heruntergeladen"; woche_zaehlen heruntergeladen "$n" ;;
            move|rename) if [[ "${ziel#Speicher/}" == "$PAPIERKORB_DIR"/* ]]; then logbuch "$benutzer hat „$was“ in den Papierkorb gelegt"
                         elif [[ "${was#Speicher/}" == "$PAPIERKORB_DIR"/* ]]; then logbuch "$benutzer hat „${was/$PAPIERKORB_DIR\//}“ aus dem Papierkorb wiederhergestellt nach „$ziel“"
                         else logbuch "$benutzer hat „$was“ nach „$ziel“ verschoben/umbenannt"; fi
                         woche_zaehlen verschoben ;;
            copy)        logbuch "$benutzer hat „$was“ nach „$ziel“ kopiert" ;;
            delete|bulkDelete) logbuch "$benutzer hat „$was“ endgültig gelöscht"; woche_zaehlen geloescht "$n" ;;
            userCreate|userUpdate|userDelete) ;;   # Gäste meldet gaeste.sh selbst
            *)           logbuch "$benutzer: $typ ${was:+„$was“}" ;;
        esac
        echo "$id" > "$LETZTE_ID"
    done < <(jq -c '.[]' <<<"$zeilen")
    woche_melden
    papierkorb_pruefen   # Liste im Dashboard gleich aktualisieren
    # Gäste, die etwas hochgeladen haben: eine Push je Durchlauf (nicht im Silent-Modus)
    local b name
    for b in "${!gast_hoch[@]}"; do
        silent_an && continue
        name=$(jq -r --arg b "$b" 'first(.[] | select(.benutzer == $b) | .name) // $b' "$GAESTE")
        push "Dateien: $name hat etwas hochgeladen" "$name hat ${gast_hoch[$b]} Datei(en) hochgeladen. Details im Logbuch."
    done
}

# Papierkorb: Ordner „Papierkorb“ auf jedem Stick; was darin liegt, wird nach 7 Tagen endgültig gelöscht.
# Gezählt wird ab dem Zeitpunkt, an dem die App den Eintrag zum ersten Mal im Papierkorb sieht.
# Alle Sticks zusammen landen in sensor.dateien_papierkorb (Einträge mit „quelle“).
papierkorb_pruefen() {
    local jetzt gesamt='[]' quelle wurzel liste herkunft dir eintraege name
    jetzt=$(date +%s)
    while IFS=$'	' read -r quelle wurzel liste herkunft; do
        dir="$wurzel/$PAPIERKORB_DIR"
        mkdir -p "$dir"
        [ -f "$liste" ] || echo '{}' > "$liste"
        [ -f "$herkunft" ] || echo '{}' > "$herkunft"
        eintraege=$(find "$dir" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | jq -R . | jq -s .)
        jq --argjson e "$eintraege" --argjson j "$jetzt" \
            'with_entries(select(.key as $k | $e | index($k))) as $alt | reduce $e[] as $k ($alt; .[$k] //= $j)' \
            "$liste" > "$liste.neu" && mv "$liste.neu" "$liste"
        while IFS= read -r name; do
            [ -n "$name" ] || continue
            case "$name" in */*|.|..) continue ;; esac
            rm -rf -- "$dir/$name" && logbuch "Papierkorb${quelle:+ ($quelle)}: „$name“ nach $PAPIERKORB_TAGE Tagen endgültig gelöscht"
        done < <(jq -r --argjson g $((jetzt - PAPIERKORB_TAGE * 86400)) 'to_entries[] | select(.value <= $g) | .key' "$liste")
        jq --argjson g $((jetzt - PAPIERKORB_TAGE * 86400)) 'with_entries(select(.value > $g))' "$liste" \
            > "$liste.neu" && mv "$liste.neu" "$liste"
        # Herkunft (von der Papierkorb-Weiche gemerkt) auf vorhandene Einträge kürzen
        (
            flock 9
            jq --argjson e "$eintraege" 'with_entries(select(.key as $k | $e | index($k)))' "$herkunft" > "$herkunft.neu" && mv "$herkunft.neu" "$herkunft"
        ) 9>"$LOCK"
        gesamt=$(jq --argjson g "$gesamt" --arg q "$quelle" --argjson t "$PAPIERKORB_TAGE" --slurpfile h "$herkunft" \
            '$g + [to_entries[] | {quelle: $q, name: .key, herkunft: ($h[0][.key].pfad // null),
                   loeschen_am: ((.value + $t * 86400) | strftime("%Y-%m-%dT%H:%M:%SZ"))}]' "$liste")
    done < <(jq -r '.[] | [.name, .pfad, .korbliste, .herkunft] | @tsv' "$QUELLEN")
    ha_post states/sensor.dateien_papierkorb "$(jq -n --argjson g "$gesamt" '{state: ($g | length), attributes: {
        friendly_name: "Dateien: Papierkorb", icon: "mdi:delete-clock", unit_of_measurement: "Einträge", eintraege: $g}}')"
}

# Einmal am Tag nachsehen, ob es eine neuere FileBrowser-Quantum-Version gibt (nur melden, nichts installieren)
quantum_update_pruefen() {
    local merker=/tmp/quantum_update_geprueft neueste
    [ -f "$merker" ] && [ $(( $(date +%s) - $(stat -c %Y "$merker") )) -lt 86400 ] && return
    neueste=$(curl -s -m 15 -H "Accept: application/vnd.github+json" \
        https://api.github.com/repos/gtsteffaniak/filebrowser/releases/latest | jq -r '.tag_name // empty' 2>/dev/null)
    [ -n "$neueste" ] || return
    touch "$merker"
    echo "$neueste" > /data/quantum_neueste
    quantum_update_melden
}

# Ergebnis der letzten Prüfung (auch nach einem HA-Neustart sofort wieder da)
quantum_update_melden() {
    local neueste
    neueste=$(cat /data/quantum_neueste 2>/dev/null)
    [ -n "$neueste" ] || return
    ha_post states/sensor.dateien_quantum_update "$(jq -n --arg i "${DATEIEN_QUANTUM_VERSION:-?}" --arg n "$neueste" '{
        state: (if $i == $n then "aktuell" else "Update verfügbar" end),
        attributes: {friendly_name: "Dateien: FileBrowser Quantum", icon: "mdi:update", installiert: $i, neueste: $n}}')"
}

# Ausfall-Statistik der überwachten Geräte (7 und 30 Tage) aus dem HA-Verlauf.
# Befehl: {"aktion":"statistik","geraete":{"entity_id":"Name", ...},"steckdosen":{"Name":"sensor..._summe_verbraucht", ...}}
# Ausfall = „nicht verfügbar“ (bei Echo-Konnektivität auch „aus“), nur Ausfälle ab 5 Minuten (Neustarts zählen nicht).
statistik() {
    local cmd=$1 jetzt start30 ids verlauf geraete
    geraete=$(jq -c '.geraete // {}' <<<"$cmd")
    jetzt=$(date -u +%s)
    start30=$(date -u -d "@$((jetzt - 30 * 86400))" +%Y-%m-%dT%H:%M:%SZ)
    ids=$(jq -r 'keys | join(",")' <<<"$geraete")
    if [ -n "$ids" ]; then
        verlauf=$(curl -s -m 120 -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" \
            "$HA/history/period/$start30?end_time=$(date -u +%Y-%m-%dT%H:%M:%SZ)&filter_entity_id=$ids&minimal_response&no_attributes&significant_changes_only=0")
        if jq -e 'type == "array"' >/dev/null 2>&1 <<<"$verlauf"; then
            ha_post states/sensor.geraete_ausfaelle "$(jq -c --argjson g "$geraete" --argjson jetzt "$jetzt" '
                def ts: sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601;
                def schlecht($e): . == "unavailable" or ($e | endswith("_konnektivitat")) and . == "off";
                [ .[] | select(length > 0) | .[0].entity_id as $e
                  | [ .[] | {s: .state, t: (.last_changed | ts)} ] as $p
                  | [ range(0; $p | length) | . as $i | select($p[$i].s | schlecht($e))
                      | {von: $p[$i].t, bis: (if $i + 1 < ($p | length) then $p[$i + 1].t else $jetzt end)}
                      | select(.bis - .von >= 300) ] as $aus
                  | def fenster($tage): ($jetzt - $tage * 86400) as $ab
                      | [ $aus[] | select(.bis > $ab) | {d: (.bis - ([.von, $ab] | max))} ]
                      | {anzahl: length, minuten: ((map(.d) | add // 0) / 60 | floor)};
                  {entity: $e, name: ($g[$e] // $e), woche: fenster(7), monat: fenster(30),
                   jetzt_offline: ($p[-1].s | schlecht($e))} ]
                | sort_by(-.monat.minuten) as $l
                | {state: ([$l[] | select(.woche.anzahl > 0)] | length),
                   attributes: {friendly_name: "Geräte mit Ausfällen (7 Tage)", icon: "mdi:lan-disconnect",
                                unit_of_measurement: "Geräte", geraete: $l,
                                stand: (now | strftime("%Y-%m-%dT%H:%M:%SZ"))}}' <<<"$verlauf")"
        fi
    fi
    grundlast "$(jq -c '.steckdosen // {}' <<<"$cmd")"
}

# Nächtliche Grundlast je Steckdose: Mittel der Leistung 2–5 Uhr aus dem Zählerstand (kWh), letzte Nacht und 7 Nächte
grundlast() {
    local steck=$1 ids von verlauf
    ids=$(jq -r '[.[]] | join(",")' <<<"$steck")
    [ -n "$ids" ] || return
    von=$(date -u -d "@$(( $(date -u +%s) - 8 * 86400 ))" +%Y-%m-%dT%H:%M:%SZ)
    verlauf=$(curl -s -m 120 -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" \
        "$HA/history/period/$von?end_time=$(date -u +%Y-%m-%dT%H:%M:%SZ)&filter_entity_id=$ids&minimal_response&no_attributes&significant_changes_only=0")
    jq -e 'type == "array"' >/dev/null 2>&1 <<<"$verlauf" || return
    ha_post states/sensor.strom_grundlast "$(jq -c --argjson s "$steck" '
        def ts: sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601;
        # Zählerstand zum Zeitpunkt t = letzter bekannter Wert davor
        def wert($p; $t): ([ $p[] | select(.t <= $t) ] | last | .v) // null;
        ($s | to_entries | map({key: .value, value: .key}) | from_entries) as $name
        | [ .[] | select(length > 0) | .[0].entity_id as $e
            | [ .[] | select(.state | test("^[0-9.]+$")) | {v: (.state | tonumber), t: (.last_changed | ts)} ] as $p
            | [ range(1; 9) as $tag
                | ((now | strftime("%Y-%m-%d") | strptime("%Y-%m-%d") | mktime) - ($tag - 1) * 86400) as $mitternacht
                # 2–5 Uhr Ortszeit (Winterzeit UTC+1): 01:00–04:00 UTC
                | ($mitternacht + 3600) as $a | ($mitternacht + 4 * 3600) as $b
                | select($b <= now)
                | (wert($p; $a)) as $wa | (wert($p; $b)) as $wb
                | select($wa != null and $wb != null and $wb >= $wa)
                | (($wb - $wa) * 1000 / 3) ] as $nacht
            | {name: ($name[$e] // $e), letzte_nacht_w: ($nacht[0] // null | if . then (. * 10 | round / 10) else null end),
               mittel_7_naechte_w: (if ($nacht | length) > 0 then ($nacht[0:7] | add / length * 10 | round / 10) else null end),
               naechte: ($nacht | length)} ]
        | {state: (map(.mittel_7_naechte_w // 0) | add | . * 10 | round / 10),
           attributes: {friendly_name: "Strom-Grundlast nachts (2–5 Uhr)", icon: "mdi:sleep", unit_of_measurement: "W",
                        steckdosen: ., stand: (now | strftime("%Y-%m-%dT%H:%M:%SZ"))}}' <<<"$verlauf")"
}
