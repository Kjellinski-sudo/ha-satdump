# Gästeverwaltung für den Datei-Manager (wird von run.sh eingebunden).
# Befehle kommen als JSON-Zeile über stdin (Home Assistant: hassio.addon_stdin).
# Gast-Passwörter werden nur erzeugt, an Quantum übergeben und per Push an Kjell geschickt –
# nie ins Protokoll, nie in eine Datei.

FBURL=http://127.0.0.1:8081
GAESTE=/data/gaeste.json
LOCK=/tmp/gaeste.lock
LINK=https://dateien.kjellh.de

[ -f "$GAESTE" ] || echo '[]' > "$GAESTE"

uri() { jq -rn --arg v "$1" '$v|@uri'; }

# Einmal-/Dauerpasswörter der Gäste (nur solange sie gebraucht werden): Datei mit Rechten 600,
# Anzeige im Dashboard über sensor.dateien_einmalpasswoerter (nur Admin-Dashboard, vom Recorder ausgeschlossen).
EINMAL=/data/einmalpasswoerter.json
[ -f "$EINMAL" ] || { echo '{}' > "$EINMAL"; chmod 600 "$EINMAL"; }

passwoerter_melden() {
    ha_post states/sensor.dateien_einmalpasswoerter "$(jq '{state: (keys | length), attributes: {friendly_name: "Dateien: Gast-Passwörter", icon: "mdi:key-variant", passwoerter: .}}' "$EINMAL")"
}
einmal_speichern() {   # BENUTZER PASSWORT
    (
        flock 9
        jq --arg b "$1" --arg p "$2" '.[$b] = $p' "$EINMAL" > "$EINMAL.neu" && chmod 600 "$EINMAL.neu" && mv "$EINMAL.neu" "$EINMAL"
    ) 9>"$LOCK"
    passwoerter_melden
}
einmal_loeschen() {    # BENUTZER
    (
        flock 9
        jq --arg b "$1" 'del(.[$b])' "$EINMAL" > "$EINMAL.neu" && chmod 600 "$EINMAL.neu" && mv "$EINMAL.neu" "$EINMAL"
    ) 9>"$LOCK"
    passwoerter_melden
}

# Name -> Benutzername: klein, Umlaute umschreiben, nur a-z 0-9 _ -
benutzername() {
    printf '%s' "$1" | tr '[:upper:]' '[:lower:]' \
        | sed 's/ä/ae/g; s/ö/oe/g; s/ü/ue/g; s/ß/ss/g; s/Ä/ae/g; s/Ö/oe/g; s/Ü/ue/g; s/ /_/g' \
        | tr -cd 'a-z0-9_-' | head -c 32
}

# 16 Zeichen in Vierergruppen, ohne verwechselbare Zeichen (0/O, 1/l/I)
zufallspasswort() {
    local roh
    roh=$(LC_ALL=C tr -dc 'abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789' </dev/urandom | head -c 16)
    printf '%s-%s-%s-%s' "${roh:0:4}" "${roh:4:4}" "${roh:8:4}" "${roh:12:4}"
}

admin_token() {
    curl -s -m 10 -X POST "$FBURL/api/auth/login?username=$(uri "$USER_NAME")" -H "X-Password: $(uri "$USER_PW")"
}

# fb_api METHODE PFAD [JSON über stdin] -> HTTP-Status; Antwort in /tmp/fb_api.out
fb_api() {
    local tok=$1 m=$2 p=$3
    if [ $# -ge 4 ]; then
        printf '%s' "$4" | curl -s -m 15 -o /tmp/fb_api.out -w '%{http_code}' -X "$m" "$FBURL$p" \
            -H "Authorization: Bearer $tok" -H "X-Password: $(uri "$USER_PW")" \
            -H "Content-Type: application/json" --data-binary @-
    else
        curl -s -m 15 -o /tmp/fb_api.out -w '%{http_code}' -X "$m" "$FBURL$p" \
            -H "Authorization: Bearer $tok" -H "X-Password: $(uri "$USER_PW")"
    fi
}

# Push direkt über die HA-API (keine Automation, also kein Trace mit dem Passwort)
push() {
    ha_post "services/notify/$PUSH_DIENST" "$(jq -n --arg t "$1" --arg m "$2" --arg tag "dateien_gast_$(date +%s%N)" \
        '{title: $t, message: $m, data: {tag: $tag, url: "https://dateien.kjellh.de"}}')"
}

# Ordner der obersten Ebene beider Sticks; die vom zweiten Stick mit „Speicher/“ davor
ordner_melden() {
    local liste liste2='[]' zwei=false
    liste=$(find "$MNT" -mindepth 1 -maxdepth 1 -type d ! -name '.*' ! -name 'System Volume Information' ! -name 'Papierkorb' -printf '%f\n' 2>/dev/null | sort | jq -R . | jq -s .)
    if mountpoint -q "$MNT2" 2>/dev/null; then
        zwei=true
        liste2=$(find "$MNT2" -mindepth 1 -maxdepth 1 -type d ! -name '.*' ! -name 'System Volume Information' ! -name 'Papierkorb' -printf 'Speicher/%f\n' 2>/dev/null | sort | jq -R . | jq -s .)
    fi
    ha_post states/sensor.dateien_ordner "$(jq -n --argjson o "$liste" --argjson o2 "$liste2" --argjson z "$zwei" '{state: (($o + $o2)|length),
        attributes: {ordner: ($o + $o2), stick2: $z, friendly_name: "Dateien: Ordner auf den Sticks", icon: "mdi:folder-multiple"}}')"
}

gaeste_melden() {
    ha_post states/sensor.dateien_gaeste "$(jq '{state: length, attributes: {
        friendly_name: "Dateien: Gäste", icon: "mdi:account-multiple",
        gaeste: [ .[] | {name, benutzer, recht, ordner, email, zugriff: (.zugriff // []), gesperrt: (.gesperrt // false),
                  bis: (if .bis > 0 then (.bis | strftime("%Y-%m-%dT%H:%M:%SZ")) else null end),
                  erste_anmeldung: (if .erste_anmeldung then (.erste_anmeldung | strftime("%Y-%m-%dT%H:%M:%SZ")) else null end),
                  letzte_anmeldung: (if .letzte_anmeldung then (.letzte_anmeldung | strftime("%Y-%m-%dT%H:%M:%SZ")) else null end), modus: (.modus // "einmalig")} ]}}' "$GAESTE")"
    passwoerter_melden
}

# Recht normalisieren und in Quantum-Rechte übersetzen
recht_pruefen() {
    case "$1" in
        laden|hochladen) echo laden ;;
        alles|briefkasten) echo "$1" ;;
        *) echo ansehen ;;
    esac
}
perms_fuer() {
    case "$1" in
        laden)       echo '{"view":true,"download":true,"modify":false,"delete":false,"create":true,"configured":true}' ;;
        alles)       echo '{"view":true,"download":true,"modify":true,"delete":true,"create":true,"configured":true}' ;;
        briefkasten) echo '{"view":false,"download":false,"modify":false,"delete":false,"create":true,"configured":true}' ;;
        zu)          echo '{"view":false,"download":false,"modify":false,"delete":false,"create":false,"configured":true}' ;;
        *)           echo '{"view":true,"download":false,"modify":false,"delete":false,"create":false,"configured":true}' ;;
    esac
}
perms_alle() {
    jq -n --argjson a "$(perms_fuer ansehen)" --argjson l "$(perms_fuer laden)" --argjson x "$(perms_fuer alles)"         --argjson b "$(perms_fuer briefkasten)" --argjson z "$(perms_fuer zu)" '{ansehen: $a, laden: $l, alles: $x, briefkasten: $b, zu: $z}'
}

# Zugriff planen: Liste aus „Fotos“, „Speicher/Bilder“, __neu__/__neu2__ (neuer Gast-Ordner), __alles__/__alles2__ (ganzer Stick).
# Setzt PLAN = [{quelle, alles, ordner: [...], recht}] (Recht je Stick: cmd.rechte.{Zentrale,Speicher}, sonst cmd.recht, sonst $3), ANZEIGE und RECHT_TOP. Bei Fehler: Push mit dem Titel $4 und Rückgabe 1.
# Speichergrenze je Ordner merken: PLAN[quelle].grenzen[pfad] = Zahl (GB; 0 = kein Platz) oder "u" (unbegrenzt)
grenze_merken() {   # CMD QUELLE PFAD EINTRAG
    local v
    v=$(jq -c --arg k "$4" --arg q "$2" --arg p "$3" '((.grenzen // {})[$k]) // ((.alt_grenzen // {})[$q][$p]) // "u"
        | (if type == "number" then . elif type == "string" then (try tonumber catch null) else null end) | if . != null and . >= 0 and . <= 100000 then ((. * 100 | floor) / 100) else "u" end' <<<"$1") || v='"u"'
    [ -n "$v" ] || v='"u"'
    PLAN=$(jq --arg q "$2" --arg p "$3" --argjson v "$v" 'map(if .quelle == $q then .grenzen = ((.grenzen // {}) + {($p): $v}) else . end)' <<<"$PLAN")
}

plan_bauen() {   # CMD NAME RECHT TITEL
    local cmd=$1 name=$2 recht=$3 titel=$4 liste eintrag q o wurzel
    PLAN='[]'; ANZEIGE=""
    liste=$(jq -c 'if (.ordner | type) == "array" then .ordner elif (.ordner // "") == "" then ["__alles__"] else [.ordner] end' <<<"$cmd")
    [ "$(jq 'length' <<<"$liste")" -gt 0 ] || liste='["__neu__"]'
    while IFS= read -r eintrag; do
        q="Zentrale"; wurzel="$MNT"; o="$eintrag"
        case "$o" in
            "Speicher/"*|__neu2__|__alles2__)
                if ! mountpoint -q "$MNT2" 2>/dev/null; then push "$titel" "Der Speicher ist gerade nicht eingesteckt."; return 1; fi
                q="Speicher"; wurzel="$MNT2"; o=${o#Speicher/}
                case "$o" in __neu2__) o=__neu__ ;; __alles2__) o=__alles__ ;; esac ;;
        esac
        case "$o" in
            __alles__|""|/)
                PLAN=$(jq --arg q "$q" 'if any(.[]; .quelle == $q) then map(if .quelle == $q then .alles = true else . end)
                    else . + [{quelle: $q, alles: true, ordner: []}] end' <<<"$PLAN")
                grenze_merken "$cmd" "$q" "/" "$eintrag"
                continue ;;
            __neu__) o=$(printf 'Gast-%s' "$name" | tr -d '/\\' | head -c 60); mkdir -p "$wurzel/$o" ;;
            *) if [[ "$o" == */* || "$o" == .* || "$o" == Papierkorb || ! -d "$wurzel/$o" ]]; then
                   push "$titel" "Der Ordner „$o“ wurde auf $q nicht gefunden."; return 1
               fi ;;
        esac
        PLAN=$(jq --arg q "$q" --arg o "$o" 'if any(.[]; .quelle == $q) then map(if .quelle == $q then .ordner = (.ordner + [$o] | unique) else . end)
            else . + [{quelle: $q, alles: false, ordner: [$o]}] end' <<<"$PLAN")
        grenze_merken "$cmd" "$q" "/$o" "$eintrag"
    done < <(jq -r '.[]' <<<"$liste")
    # Ganzer Stick schlägt einzelne Ordner auf demselben Stick
    PLAN=$(jq 'map(if .alles then .ordner = [] | .grenzen = ((.grenzen // {}) | with_entries(select(.key == "/"))) else . end)' <<<"$PLAN")
    # Recht je Stick
    PLAN=$(jq --argjson c "$cmd" --arg d "$recht" 'def norm: if . == "laden" or . == "hochladen" then "laden" elif . == "alles" or . == "briefkasten" then . else "ansehen" end;
        map(.recht = ((($c.rechte // {})[.quelle] // $c.recht // $d) | norm))' <<<"$PLAN")
    RECHT_TOP=$(jq -r '[.[].recht] | unique | if length == 1 then .[0] else "gemischt" end' <<<"$PLAN")
    # Briefkasten sieht keine Ordner, kann also nur in genau einen Ordner (bzw. einen ganzen Stick) einwerfen (je Stick)
    if jq -e 'any(.[]; .recht == "briefkasten" and ((if .alles then 1 else (.ordner | length) end) > 1))' >/dev/null <<<"$PLAN"; then
        push "$titel" "Ein Briefkasten kann auf einem Stick nur einen Ordner bekommen. Bitte genau einen auswählen."; return 1
    fi
    # Anzeige: „Fotos, Speicher/Bilder“ bzw. „Alles in Zentrale“
    ANZEIGE=$(jq -r '[.[] | . as $e | if .alles then "Alles in " + .quelle
        else (.ordner[] | if $e.quelle == "Zentrale" then . else $e.quelle + "/" + . end) end] | join(", ")' <<<"$PLAN")
}

# Rechte und Ordner eines Gastes setzen und gegenprüfen. Rückgabe 0 = genau wie geplant, sonst 1.
rechte_anwenden() {   # TOK BENUTZER PLAN RECHT [EXTRA-JSON]; RECHT = Standard, wenn ein Stick kein eigenes Recht hat; „zu“ sperrt alles
    local tok=$1 benutzer=$2 plan=$3 recht=$4 extra=${5:-'{}'} loeschen=${6:-'{}'} scopes code q o
    # Speicher: ganzer Stick bzw. ein Ordner -> Startordner; mehrere Ordner -> Start „/“ plus Zugriffsregeln
    scopes=$(jq --argjson pm "$(perms_alle)" --arg d "$recht" 'map({name: .quelle, permissions: ($pm[(if $d == "zu" then "zu" else (.recht // $d) end)] // $pm.ansehen),
        scope: (if .alles then "/" elif (.ordner | length) == 1 then "/" + .ordner[0] else "/" end)})' <<<"$plan")
    code=$(fb_api "$tok" PATCH "/api/users?username=$(uri "$benutzer")" "$(jq -n --arg u "$benutzer" --argjson sc "$scopes" --argjson ex "$extra" \
        '{which: (["scopes"] + ($ex | keys)), data: ({username: $u, scopes: $sc} + $ex)}')")
    [ "$code" = 204 ] || [ "$code" = 200 ] || return 1
    while IFS=$'\t' read -r q o; do
        [ "$(regel_setzen "$tok" "$q" "$o" "$benutzer")" = 200 ] || return 1
    done < <(jq -r '.[] | select((.alles | not) and (.ordner | length) > 1) | (.quelle as $q | ([$q, "/"], (.ordner[] | [$q, "/" + .])) | @tsv)' <<<"$plan")
    # Gegenprobe: Speicher, Startordner, Rechte und Zugriffsregeln genau wie geplant
    fb_api "$tok" GET "/api/users?username=$(uri "$benutzer")" >/dev/null
    jq -e --argjson sc "$scopes" '([.scopes[] | {name, scope}] | sort_by(.name)) == ([$sc[] | {name, scope}] | sort_by(.name))
        and (.permissions.admin | not) and (.permissions.share | not)
        and (([.scopes[] | {name, permissions: (.permissions | {view, download, modify, delete, create})}] | sort_by(.name))
            == ([$sc[] | {name, permissions: (.permissions | {view, download, modify, delete, create})}] | sort_by(.name)))' \
        /tmp/fb_api.out >/dev/null 2>&1 || return 1
    while IFS= read -r q; do
        fb_api "$tok" GET "/api/access?source=$(uri "$q")" >/dev/null
        jq -e --arg b "$benutzer" --argjson e "$(jq --arg q "$q" '[.[] | select(.quelle == $q) | .ordner[]] | sort' <<<"$plan")" '
            (to_entries | map(select(.value.allow.users | index($b))) | map(.key | ltrimstr("/") | rtrimstr("/")) | sort) == $e
            and ((.["/"].deny.users // []) | index($b)) != null' /tmp/fb_api.out >/dev/null 2>&1 || return 1
    done < <(jq -r '.[] | select((.alles | not) and (.ordner | length) > 1) | .quelle' <<<"$plan")
    grenzen_anwenden "$tok" "$benutzer" "$plan" "$loeschen" || return 1
    return 0
}

# Speichergrenzen je Ordner setzen (Ordner-Quoten des Datei-Managers, nur für diesen Gast) und gegenprüfen.
# Zahl > 0 = so viele GB (Ordnergröße insgesamt), 0 = kein Platz (1-Byte-Grenze), „u“ = unbegrenzt (keine Grenze).
# LOESCHEN = {quelle: [pfade]}: zusätzlich zu entfernende alte Grenzen
grenzen_anwenden() {   # TOK BENUTZER PLAN [LOESCHEN]
    local tok=$1 benutzer=$2 plan=$3 loeschen=${4:-'{}'} q p w cur code
    while IFS=$'\t' read -r q p w; do
        code=$(fb_api "$tok" GET "/api/quotas?source=$(uri "$q")&path=$(uri "$p")&username=$(uri "$benutzer")")
        cur=0; [ "$code" = 200 ] && cur=$(jq -r '.[0].limitBytes // 0' /tmp/fb_api.out 2>/dev/null); [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
        if [ "$w" -gt 0 ]; then
            if [ "$cur" -eq "$w" ]; then continue
            elif [ "$cur" -gt 0 ]; then
                code=$(fb_api "$tok" PATCH "/api/quotas?username=$(uri "$benutzer")" "$(jq -nc --arg s "$q" --arg p "$p" --argjson l "$w" '{source: $s, path: $p, limitBytes: $l}')")
            else
                code=$(fb_api "$tok" POST /api/quotas "$(jq -nc --arg s "$q" --arg p "$p" --arg u "$benutzer" --argjson l "$w" '{source: $s, path: $p, username: $u, limitBytes: $l}')")
            fi
            [ "$code" = 200 ] || [ "$code" = 201 ] || [ "$code" = 204 ] || return 1
        elif [ "$cur" -gt 0 ]; then
            code=$(fb_api "$tok" DELETE "/api/quotas?source=$(uri "$q")&path=$(uri "$p")&username=$(uri "$benutzer")")
            [ "$code" = 204 ] || [ "$code" = 200 ] || [ "$code" = 404 ] || return 1
        fi
        # Gegenprobe
        code=$(fb_api "$tok" GET "/api/quotas?source=$(uri "$q")&path=$(uri "$p")&username=$(uri "$benutzer")")
        cur=0; [ "$code" = 200 ] && cur=$(jq -r '.[0].limitBytes // 0' /tmp/fb_api.out 2>/dev/null); [[ "$cur" =~ ^[0-9]+$ ]] || cur=0
        [ "$cur" -eq "$w" ] || return 1
    done < <(jq -r --argjson l "$loeschen" '
        ([.[] | .quelle as $q | (.grenzen // {}) | to_entries[] | [$q, .key, (if .value == "u" then 0 elif .value > 0 then ((.value * 1000000000) | floor) else 1 end)]]) as $soll
        | ($soll + [ $l | to_entries[] | .key as $q | .value[] | . as $p | select(($soll | any(.[0] == $q and .[1] == $p)) | not) | [$q, $p, 0] ]) | .[] | @tsv' <<<"$plan")
    return 0
}

# Alle Ordner-Grenzen eines Gastes entfernen (vor dem Löschen des Gastes)
grenzen_entfernen() {   # TOK BENUTZER ZUGRIFF-JSON
    local tok=$1 benutzer=$2 zugriff=$3 q p
    while IFS=$'\t' read -r q p; do
        fb_api "$tok" DELETE "/api/quotas?source=$(uri "$q")&path=$(uri "$p")&username=$(uri "$benutzer")" >/dev/null
    done < <(jq -r '(. // [])[] | .quelle as $q | (.grenzen // {}) | keys[] | [$q, .] | @tsv' <<<"$zugriff")
}

gast_anlegen() {
    local cmd=$1 name benutzer tage ordner recht modus email scope perms pw tok code bis jetzt rp lp hinweis plan anzeige
    name=$(jq -r '.name // ""' <<<"$cmd" | head -c 40)
    benutzer=$(benutzername "$name")
    tage=$(jq -r '.tage // 7' <<<"$cmd"); [[ "$tage" =~ ^[0-9]+$ ]] || tage=7
    ordner=$(jq -r '.ordner // ""' <<<"$cmd")
    recht=$(jq -r '.recht // "ansehen"' <<<"$cmd")
    modus=$(jq -r '.passwort // "einmalig"' <<<"$cmd")
    email=$(jq -r '.email // ""' <<<"$cmd" | head -c 100)

    if [ "${#benutzer}" -lt 2 ]; then push "Dateien: Gast nicht angelegt" "Bitte einen Namen mit mindestens 2 Buchstaben eingeben."; return; fi
    if [ "$benutzer" = "$(benutzername "$USER_NAME")" ] || jq -e --arg b "$benutzer" 'any(.[]; .benutzer == $b)' "$GAESTE" >/dev/null; then
        push "Dateien: Gast nicht angelegt" "Den Benutzer „$benutzer“ gibt es schon. Bitte einen anderen Namen wählen oder den alten Gast zuerst löschen."; return
    fi
    plan_bauen "$cmd" "$name" "$recht" "Dateien: Gast nicht angelegt" || return
    plan=$PLAN; anzeige=$ANZEIGE
    recht=$RECHT_TOP
    case "$modus" in
        dauerhaft) rp=false; lp=true ;;
        selbst)    rp=false; lp=false ;;
        *) modus=einmalig; rp=true; lp=false ;;
    esac

    if [ "$modus" != selbst ] && [ "${PW_PUSH:-false}" != true ]; then
        push "Dateien: Gast nicht angelegt" "Zufallspasswörter per Push sind noch nicht freigeschaltet (erst nach dem Home-Assistant-Neustart). Bitte vorerst „Selbst festlegen“ wählen."; return
    fi
    tok=$(admin_token)
    pw=$(zufallspasswort)
    code=$(fb_api "$tok" POST /api/users "$(jq -n --arg u "$benutzer" --arg p "$pw" '{which: [], data: {username: $u, password: $p,
        loginMethod: "password", permissions: {admin: false, api: false, share: false, realtime: false}}}')")
    if [ "$code" != 201 ]; then
        echo "[dateien] Gast anlegen fehlgeschlagen (HTTP $code)."
        push "Dateien: Gast nicht angelegt" "Der Datei-Manager hat das Anlegen abgelehnt (Fehler $code)."; return
    fi
    if ! rechte_anwenden "$tok" "$benutzer" "$plan" ansehen "$(jq -n --argjson rp "$rp" --argjson lp "$lp" '{requirePasswordChange: $rp, lockPassword: $lp}')"; then
        regeln_entfernen "$tok" "$benutzer"
        fb_api "$tok" DELETE "/api/users?username=$(uri "$benutzer")" >/dev/null
        echo "[dateien] Gast-Rechte ließen sich nicht sicher setzen, Gast wieder entfernt."
        push "Dateien: Gast nicht angelegt" "Die Rechte ließen sich nicht sicher auf die gewählten Ordner begrenzen. Der Gast wurde wieder entfernt."; return
    fi


    jetzt=$(date +%s)
    if [ "$tage" -gt 0 ]; then bis=$((jetzt + tage * 86400)); else bis=0; fi
    (
        flock 9
        jq --arg n "$name" --arg b "$benutzer" --arg r "$recht" --arg o "$anzeige" --arg e "$email" \
           --arg m "$modus" --argjson bis "$bis" --argjson j "$jetzt" \
           --argjson z "$plan" '. + [{name: $n, benutzer: $b, recht: $r, ordner: $o, zugriff: $z, email: $e, modus: $m, bis: $bis, angelegt: $j, erste_anmeldung: null}]' \
           "$GAESTE" > "$GAESTE.neu" && mv "$GAESTE.neu" "$GAESTE"
    ) 9>"$LOCK"
    gaeste_melden
    ordner_melden
    echo "[dateien] Gast „$benutzer“ angelegt ($recht, $anzeige, $tage Tage)."
    logbuch "Gast $name ($benutzer) angelegt: $recht, Ordner $anzeige, $([ "$tage" -gt 0 ] && echo "$tage Tage" || echo unbegrenzt)"

    case "$recht" in
        ansehen) hinweis="nur ansehen (Vorschau), kein Herunterladen" ;;
        laden) hinweis="ansehen, herunterladen und hochladen" ;;
        alles) hinweis="alles: ansehen, herunter-/hochladen, umbenennen, Ordner anlegen, löschen (in den Papierkorb)" ;;
        briefkasten) hinweis="Briefkasten: nur einwerfen (Menü > Datei-Aktionen > Hochladen), nichts sehen" ;;
        gemischt) hinweis="je Stick unterschiedliche Rechte: $(jq -r '[.[] | .quelle + ": " + .recht] | join(", ")' <<<"$plan")" ;;
    esac
    local gueltig="unbegrenzt"
    [ "$bis" -gt 0 ] && gueltig="bis $(TZ=Europe/Berlin date -d "@$bis" '+%d.%m.%Y %H:%M')"
    local cf="Cloudflare: E-Mail des Gastes in die Regel „Gäste“ eintragen."
    [ -n "$email" ] && cf="Cloudflare: $email in die Regel „Gäste“ eintragen."
    case "$modus" in
        einmalig)  push "Dateien: Gast $name angelegt" "Benutzer: $benutzer
Einmal-Passwort: $pw
(muss beim ersten Login geändert werden)
Ordner: $anzeige · $hinweis
Gültig: $gueltig
$LINK
$cf" ;;
        dauerhaft) push "Dateien: Gast $name angelegt" "Benutzer: $benutzer
Passwort: $pw
Ordner: $anzeige · $hinweis
Gültig: $gueltig
$LINK
$cf" ;;
        selbst)    push "Dateien: Gast $name angelegt" "Benutzer: $benutzer
Passwort bitte selbst setzen: im Datei-Manager Einstellungen > Benutzerverwaltung > $benutzer.
Ordner: $anzeige · $hinweis
Gültig: $gueltig
$cf" ;;
    esac
    [ "$modus" != selbst ] && einmal_speichern "$benutzer" "$pw"
    pw=""
    ha_post events/dateien_gast_angelegt "$(jq -n --arg b "$benutzer" --arg r "$recht" --arg o "$anzeige" '{benutzer: $b, recht: $r, ordner: $o}')"
}

# Gesperrter Gast: alle Rechte aus (wirkt sofort, auch bei schon angemeldeten Geräten)

# gast_sperren BENUTZER EINTRAG true|false – Gast vorübergehend sperren (Passwort ungültig + alle Rechte aus) bzw. wieder freigeben (neues Einmal-Passwort)
gast_sperren() {
    local benutzer=$1 eintrag=$2 sperren=$3 titel="Dateien: Gast nicht gesperrt" tok pw name plan recht code
    name=$(jq -r .name <<<"$eintrag"); plan=$(jq -c --arg r "$(jq -r .recht <<<"$eintrag")" '(.zugriff // null) | if . == null then null else map(.recht = (.recht // $r)) end' <<<"$eintrag"); recht=$(jq -r .recht <<<"$eintrag")
    if [ "$plan" = null ]; then push "$titel" "Von $name sind die Ordner nicht gespeichert, das Sperren geht nicht."; return; fi
    tok=$(admin_token)
    if [ "$sperren" = true ]; then
        pw=$(zufallspasswort)   # wird nirgends gespeichert: das alte Passwort ist damit ungültig
        code=$(fb_api "$tok" PATCH "/api/users?username=$(uri "$benutzer")" "$(jq -n --arg u "$benutzer" --arg p "$pw" \
            '{which: ["password", "requirePasswordChange"], data: {username: $u, password: $p, requirePasswordChange: true}}')")
        pw=""
        if { [ "$code" != 200 ] && [ "$code" != 204 ]; } || ! rechte_anwenden "$tok" "$benutzer" "$plan" zu; then
            echo "[dateien] Gast „$benutzer“ sperren fehlgeschlagen."
            push "$titel" "$name konnte nicht sicher gesperrt werden. Bitte im Gäste-Manager prüfen."; return
        fi
        ( flock 9; jq --arg b "$benutzer" 'map(if .benutzer == $b then .gesperrt = true else . end)' "$GAESTE" > "$GAESTE.neu" && mv "$GAESTE.neu" "$GAESTE" ) 9>"$LOCK"
        einmal_loeschen "$benutzer"
        gaeste_melden
        echo "[dateien] Gast „$benutzer“ gesperrt."
        logbuch "Gast $name ($benutzer) gesperrt"
        push "Dateien: Gast $name gesperrt" "$name kommt nicht mehr in den Datei-Manager, bis du ihn im Gäste-Manager wieder freigibst."
    else
        if ! rechte_anwenden "$tok" "$benutzer" "$plan" ansehen; then
            rechte_anwenden "$tok" "$benutzer" "$plan" zu >/dev/null
            echo "[dateien] Gast „$benutzer“ freigeben fehlgeschlagen."
            push "Dateien: Gast nicht freigegeben" "Die Rechte von $name ließen sich nicht sicher setzen. Er bleibt gesperrt."; return
        fi
        ( flock 9; jq --arg b "$benutzer" 'map(if .benutzer == $b then .gesperrt = false else . end)' "$GAESTE" > "$GAESTE.neu" && mv "$GAESTE.neu" "$GAESTE" ) 9>"$LOCK"
        echo "[dateien] Gast „$benutzer“ freigegeben."
        logbuch "Gast $name ($benutzer) wieder freigegeben"
        gast_passwort "$(jq -nc --arg b "$benutzer" '{benutzer: $b, modus: "einmalig"}')"   # meldet auch den Gast neu
    fi
}

# gast_aendern: Rechte, Ordner, Zugangsdauer, E-Mail und Anzeigename eines bestehenden Gastes ändern (Passwort: gast_passwort).
# Felder (alle außer benutzer optional, was fehlt bleibt wie es ist): name, email, recht, ordner [Liste], tage (ab jetzt; 0 = unbegrenzt)
gast_aendern() {
    local cmd=$1 titel="Dateien: Gast nicht geändert" benutzer eintrag name email recht tage bis jetzt plan anzeige perms tok
    local alt_plan alt_recht alt_email alt_bis ordner_alt aenderung=false zugriff_neu=false
    benutzer=$(benutzername "$(jq -r '.benutzer // ""' <<<"$cmd")")
    eintrag=$(jq -c --arg b "$benutzer" 'first(.[] | select(.benutzer == $b)) // empty' "$GAESTE")
    [ -n "$eintrag" ] || { push "$titel" "Den Gast „$benutzer“ gibt es nicht."; return; }
    alt_recht=$(jq -r .recht <<<"$eintrag")
    alt_plan=$(jq -c --arg r "$alt_recht" '(.zugriff // null) | if . == null then null else map(.recht = (.recht // $r)) end' <<<"$eintrag")
    alt_email=$(jq -r '.email // ""' <<<"$eintrag"); alt_bis=$(jq -r '.bis // 0' <<<"$eintrag")
    local gesperrt plus
    gesperrt=$(jq -r '.gesperrt // false' <<<"$eintrag")
    if jq -e 'has("gesperrt")' >/dev/null <<<"$cmd"; then gast_sperren "$benutzer" "$eintrag" "$(jq -r '.gesperrt' <<<"$cmd")"; return; fi
    name=$(jq -r '.name // ""' <<<"$cmd" | head -c 40); [ -n "$name" ] || name=$(jq -r .name <<<"$eintrag")
    if jq -e 'has("email")' >/dev/null <<<"$cmd"; then email=$(jq -r '.email // ""' <<<"$cmd" | head -c 100); else email=$alt_email; fi
    # Rechte je Stick: cmd.rechte {Zentrale, Speicher} oder cmd.recht für alle; nichts mitgeschickt = bisherige behalten
    if [ "$alt_plan" != null ] && ! jq -e 'has("rechte") or has("recht")' >/dev/null <<<"$cmd"; then
        cmd=$(jq -c --argjson a "$alt_plan" '. + {rechte: ($a | map({key: .quelle, value: .recht}) | from_entries)}' <<<"$cmd")
    fi
    if [ "$alt_plan" != null ]; then
        cmd=$(jq -c --argjson a "$alt_plan" '. + {alt_grenzen: ($a | map({key: .quelle, value: (.grenzen // {})}) | from_entries)}' <<<"$cmd")
    fi
    jetzt=$(date +%s)
    tage=$(jq -r '.tage // ""' <<<"$cmd")
    if [[ "$tage" =~ ^[0-9]+$ ]]; then
        if [ "$tage" -gt 0 ]; then bis=$((jetzt + tage * 86400)); else bis=0; fi
    else bis=$alt_bis; fi
    # Verlängern: plus_tage zählt ab dem bisherigen Ablauf (oder ab jetzt, falls schon abgelaufen); unbegrenzte Gäste bleiben unbegrenzt
    plus=$(jq -r '.plus_tage // ""' <<<"$cmd")
    if [[ "$plus" =~ ^[0-9]+$ ]] && [ "$plus" -gt 0 ] && [ "$alt_bis" -gt 0 ]; then
        bis=$(( (alt_bis > jetzt ? alt_bis : jetzt) + plus * 86400 ))
    fi

    # Ordner: nicht mitgeschickt = bisherige behalten
    if jq -e '(.ordner | type) == "array" and (.ordner | length) == 0' >/dev/null <<<"$cmd"; then
        push "$titel" "Bitte mindestens einen Ordner (oder einen ganzen Speicher) auswählen."; return
    fi
    if ! jq -e 'has("ordner")' >/dev/null <<<"$cmd"; then
        [ "$alt_plan" != null ] || { push "$titel" "Die bisherigen Ordner von $name sind nicht gespeichert. Bitte Ordner neu auswählen."; return; }
        ordner_alt=$(jq -c '[.[] | . as $e | if .alles then (if $e.quelle == "Zentrale" then "__alles__" else "__alles2__" end)
            else (.ordner[] | if $e.quelle == "Zentrale" then . else "Speicher/" + . end) end]' <<<"$alt_plan")
        cmd=$(jq -c --argjson o "$ordner_alt" '. + {ordner: $o}' <<<"$cmd")
    fi
    plan_bauen "$cmd" "$name" "$alt_recht" "$titel" || return
    plan=$PLAN; anzeige=$ANZEIGE; recht=$RECHT_TOP
    # Gesperrte Gäste bleiben gesperrt (alle Rechte aus), bis sie freigegeben werden
    local standard=ansehen; [ "$gesperrt" = true ] && standard=zu

    if [ "$alt_plan" = null ] || [ "$(jq -c 'sort_by(.quelle)' <<<"$plan")" != "$(jq -c 'sort_by(.quelle)' <<<"$alt_plan")" ]; then
        zugriff_neu=true
    fi
    if [ "$zugriff_neu" = true ]; then
        tok=$(admin_token)
        regeln_entfernen "$tok" "$benutzer"
        local weg; weg=$(jq -nc --argjson a "${alt_plan:-null}" --argjson n "$plan" '[($a // []), $n] | add | group_by(.quelle) | map({key: .[0].quelle, value: ([.[] | (.grenzen // {}) | keys[]] | unique)}) | from_entries')
        if ! rechte_anwenden "$tok" "$benutzer" "$plan" "$standard" '{}' "$weg"; then
            regeln_entfernen "$tok" "$benutzer"
            if [ "$alt_plan" != null ] && rechte_anwenden "$tok" "$benutzer" "$alt_plan" "$standard" '{}' "$weg"; then
                echo "[dateien] Gast „$benutzer“ ändern fehlgeschlagen, alter Zustand wiederhergestellt."
                push "$titel" "Die neuen Rechte für $name ließen sich nicht sicher setzen. Es gilt wieder alles wie vorher."
            else
                echo "[dateien] Gast „$benutzer“ ändern fehlgeschlagen, Wiederherstellung auch."
                push "$titel" "ACHTUNG: Die Rechte von $name ließen sich weder ändern noch zurücksetzen. Bitte im Gäste-Manager prüfen oder den Gast löschen."
            fi
            return
        fi
    fi
    (
        flock 9
        jq --arg b "$benutzer" --arg n "$name" --arg r "$recht" --arg o "$anzeige" --arg e "$email" \
           --argjson bis "$bis" --argjson z "$plan" \
           'map(if .benutzer == $b then .name = $n | .recht = $r | .ordner = $o | .zugriff = $z | .email = $e | .bis = $bis else . end)' \
           "$GAESTE" > "$GAESTE.neu" && mv "$GAESTE.neu" "$GAESTE"
    ) 9>"$LOCK"
    gaeste_melden
    ordner_melden
    local gueltig="unbegrenzt"
    [ "$bis" -gt 0 ] && gueltig="bis $(TZ=Europe/Berlin date -d "@$bis" '+%d.%m.%Y %H:%M')"
    local cf=""
    if [ "$email" != "$alt_email" ]; then
        cf="
Cloudflare: "
        [ -n "$alt_email" ] && cf="${cf}$alt_email aus der Regel „Gäste“ entfernen, "
        [ -n "$email" ] && cf="${cf}$email in die Regel „Gäste“ eintragen." || cf="${cf}keine neue E-Mail eingetragen."
    fi
    echo "[dateien] Gast „$benutzer“ geändert ($recht, $anzeige, $gueltig)."
    logbuch "Gast $name ($benutzer) geändert: $recht, Ordner $anzeige, $gueltig"
    push "Dateien: Gast $name geändert" "Recht: $(jq -r 'map(.quelle + ": " + .recht + (if ((.grenzen // {}) | map(select(. != "u")) | length) > 0 then " (Grenzen: " + ((.grenzen // {}) | to_entries | map((.key | ltrimstr("/")) + "=" + (if .value == "u" then "∞" else (.value | tostring) + " GB" end)) | join(", ")) + ")" else "" end)) | join(", ")' <<<"$plan")
Ordner: $anzeige
Zugang: $gueltig$cf"
}

# gast_entfernen BENUTZER GRUND(geloescht|abgelaufen)
gast_entfernen() {
    local benutzer=$1 grund=$2 tok code eintrag email name
    eintrag=$(jq -c --arg b "$benutzer" 'first(.[] | select(.benutzer == $b)) // empty' "$GAESTE")
    [ -n "$eintrag" ] || { echo "[dateien] Gast „$benutzer“ unbekannt."; return; }
    name=$(jq -r .name <<<"$eintrag"); email=$(jq -r .email <<<"$eintrag")
    tok=$(admin_token)
    regeln_entfernen "$tok" "$benutzer"
    grenzen_entfernen "$tok" "$benutzer" "$(jq -c '.zugriff // []' <<<"$eintrag")"
    code=$(fb_api "$tok" DELETE "/api/users?username=$(uri "$benutzer")")
    if [ "$code" != 200 ] && [ "$code" != 204 ] && [ "$code" != 404 ]; then
        echo "[dateien] Gast löschen fehlgeschlagen (HTTP $code)."
        push "Dateien: Gast nicht gelöscht" "Gast $name konnte nicht gelöscht werden (Fehler $code). Ich versuche es in 5 Minuten erneut."; return
    fi
    (
        flock 9
        jq --arg b "$benutzer" 'map(select(.benutzer != $b))' "$GAESTE" > "$GAESTE.neu" && mv "$GAESTE.neu" "$GAESTE"
    ) 9>"$LOCK"
    gaeste_melden
    einmal_loeschen "$benutzer"
    echo "[dateien] Gast „$benutzer“ entfernt ($grund)."
    logbuch "Gast $name ($benutzer) $([ "$grund" = abgelaufen ] && echo "abgelaufen und gelöscht" || echo gelöscht)"
    local was="gelöscht"; [ "$grund" = abgelaufen ] && was="ist abgelaufen und wurde gelöscht"
    local cf="Bitte die E-Mail des Gastes bei Cloudflare aus der Regel „Gäste“ entfernen."
    [ -n "$email" ] && cf="Bitte $email bei Cloudflare aus der Regel „Gäste“ entfernen."
    push "Dateien: Gast $name $([ "$grund" = abgelaufen ] && echo abgelaufen || echo gelöscht)" "Gast $name ($benutzer) $was. $cf"
    ha_post events/dateien_gast_entfernt "$(jq -n --arg b "$benutzer" --arg g "$grund" '{benutzer: $b, grund: $g}')"
}

gaeste_ablauf_pruefen() {
    local jetzt b
    jetzt=$(date +%s)
    for b in $(jq -r --argjson j "$jetzt" '.[] | select(.bis > 0 and .bis <= $j) | .benutzer' "$GAESTE"); do
        gast_entfernen "$b" abgelaufen
    done
}

# Aus der Log-Zeile: erste Anmeldung eines Gastes erkennen (200 = drin, 403 = muss Passwort ändern)
gast_anmeldung_pruefen() {
    local benutzer=$1 eintrag erste=false
    benutzer=$(printf '%s' "$benutzer" | tr '[:upper:]' '[:lower:]')
    eintrag=$(jq -c --arg b "$benutzer" 'first(.[] | select(.benutzer == $b)) // empty' "$GAESTE")
    [ -n "$eintrag" ] || return
    [ "$(jq -r '.erste_anmeldung // "nie"' <<<"$eintrag")" = nie ] && erste=true
    (
        flock 9
        jq --arg b "$benutzer" --argjson j "$(date +%s)" --argjson e "$erste" \
            'map(if .benutzer == $b then (.letzte_anmeldung = $j) | (if $e then .erste_anmeldung = $j else . end) else . end)' \
            "$GAESTE" > "$GAESTE.neu" && mv "$GAESTE.neu" "$GAESTE"
    ) 9>"$LOCK"
    gaeste_melden
    [ "$erste" = true ] || return
    [ "$(jq -r '.modus // "einmalig"' <<<"$eintrag")" = dauerhaft ] || einmal_loeschen "$benutzer"
    logbuch "Gast $(jq -r .name <<<"$eintrag") hat sich zum ersten Mal angemeldet"
    push "Dateien: Gast $(jq -r .name <<<"$eintrag") meldet sich an" "$(jq -r .name <<<"$eintrag") hat sich zum ersten Mal im Datei-Manager angemeldet."
    ha_post events/dateien_gast_erste_anmeldung "$(jq -n --arg b "$benutzer" '{benutzer: $b}')"
}

# gast_passwort: Passwort eines Gastes neu vergeben. modus „einmalig“ = Zufallspasswort, muss beim Login geändert werden (wird im Dashboard angezeigt);
# modus „festlegen“ = eigenes Passwort (mind. 12 Zeichen), gilt dauerhaft, wird nur per Push bestätigt.
gast_passwort() {
    local cmd=$1 benutzer modus pw eintrag name tok code rp
    benutzer=$(benutzername "$(jq -r '.benutzer // ""' <<<"$cmd")")
    eintrag=$(jq -c --arg b "$benutzer" 'first(.[] | select(.benutzer == $b)) // empty' "$GAESTE")
    [ -n "$eintrag" ] || { push "Dateien: Passwort nicht geändert" "Den Gast „$benutzer“ gibt es nicht."; return; }
    name=$(jq -r .name <<<"$eintrag")
    if [ "$(jq -r '.gesperrt // false' <<<"$eintrag")" = true ]; then push "Dateien: Passwort nicht geändert" "$name ist gesperrt. Bitte erst im Gäste-Manager freigeben."; return; fi
    modus=$(jq -r '.modus // "einmalig"' <<<"$cmd")
    if [ "$modus" = festlegen ]; then
        pw=$(jq -r '.passwort // ""' <<<"$cmd")
        if [ "${#pw}" -lt 12 ]; then push "Dateien: Passwort nicht geändert" "Das Passwort für $name muss mindestens 12 Zeichen haben."; return; fi
        rp=false
    else
        modus=einmalig; pw=$(zufallspasswort); rp=true
    fi
    tok=$(admin_token)
    code=$(fb_api "$tok" PATCH "/api/users?username=$(uri "$benutzer")" "$(jq -n --arg u "$benutzer" --arg p "$pw" --argjson rp "$rp" \
        '{which: ["password", "requirePasswordChange"], data: {username: $u, password: $p, requirePasswordChange: $rp}}')")
    if [ "$code" != 200 ] && [ "$code" != 204 ]; then
        echo "[dateien] Passwort für „$benutzer“ ändern fehlgeschlagen (HTTP $code)."
        push "Dateien: Passwort nicht geändert" "Der Datei-Manager hat die Änderung für $name abgelehnt (Fehler $code)."; pw=""; return
    fi
    (
        flock 9
        jq --arg b "$benutzer" --arg m "$([ "$modus" = einmalig ] && echo einmalig || echo dauerhaft)" \
           'map(if .benutzer == $b then .modus = $m | .erste_anmeldung = (if $m == "einmalig" then null else .erste_anmeldung end) else . end)' \
           "$GAESTE" > "$GAESTE.neu" && mv "$GAESTE.neu" "$GAESTE"
    ) 9>"$LOCK"
    if [ "$modus" = einmalig ]; then
        einmal_speichern "$benutzer" "$pw"
        push "Dateien: Neues Einmal-Passwort für $name" "Benutzer: $benutzer
Einmal-Passwort: $pw
(muss beim ersten Login geändert werden)
$LINK"
    else
        einmal_loeschen "$benutzer"
        push "Dateien: Passwort für $name gesetzt" "Das Passwort für $benutzer wurde von dir festgelegt und gilt dauerhaft."
    fi
    gaeste_melden
    echo "[dateien] Passwort für „$benutzer“ neu vergeben ($modus)."
    logbuch "Passwort von Gast $name ($benutzer) neu vergeben ($modus)"
    pw=""
}

befehl_ausfuehren() {
    local cmd=$1 aktion
    jq -e . >/dev/null 2>&1 <<<"$cmd" || { echo "[dateien] Unbekannte Eingabe ignoriert."; return; }
    aktion=$(jq -r '.aktion // ""' <<<"$cmd")
    case "$aktion" in
        gast_anlegen)  gast_anlegen "$cmd" ;;
        gast_passwort) gast_passwort "$cmd" ;;
        gast_aendern)  gast_aendern "$cmd" ;;
        gast_loeschen) gast_entfernen "$(benutzername "$(jq -r '.benutzer // ""' <<<"$cmd")")" geloescht ;;
        ordner)        ordner_melden; gaeste_melden ;;
        backup_jetzt)  backup_jetzt ;;
        melden)        alles_melden ;;
        wochenbericht) wochenbericht_ablegen "$cmd" ;;
        alarm_archiv)  alarm_archiv "$cmd" ;;
        extern)        extern_pruefen ;;
        statistik)     statistik "$cmd" ;;
        wiederherstellen) wiederherstellen "$(jq -r '.quelle // "Zentrale"' <<<"$cmd")" "$(jq -r '.name // ""' <<<"$cmd")" ;;
        *) echo "[dateien] Unbekannte Aktion ignoriert." ;;
    esac
}

# Papierkorb: Eintrag an seinen alten Platz zurück – dieselbe Weiche wie der Menüpunkt im Datei-Manager
wiederherstellen() {
    local quelle=${1:-Zentrale} name=$2 tok antwort
    case "$name" in ""|*/*|.|..) push "Dateien: nicht wiederhergestellt" "Ungültiger Name."; return ;; esac
    tok=$(admin_token)
    antwort=$(curl -s -m 60 -X POST http://127.0.0.1:8082/dateien-api/wiederherstellen -H "Authorization: Bearer $tok" \
        -H "Content-Type: application/json" -d "$(jq -n --arg q "$quelle" --arg n "$name" '{quelle: $q, namen: [$n]}')")
    if ! jq -e '(.wiederhergestellt // []) | length > 0' >/dev/null 2>&1 <<<"$antwort"; then
        echo "[dateien] Wiederherstellen fehlgeschlagen."
        push "Dateien: nicht wiederhergestellt" "„$name“ konnte nicht zurückgelegt werden: $(jq -r '.fehler[0].grund // .message // "unbekannter Fehler"' <<<"$antwort" 2>/dev/null)"; return
    fi
    # Logbuch-Eintrag kommt aus dem Aktivitätsprotokoll (Verschieben aus dem Papierkorb)
    papierkorb_pruefen
}

# Kjells Benutzer bekommt Zugriff auf alle eingebundenen Sticks (nach jedem Start, falls ein Stick dazukam)
admin_quellen() {
    local tok scopes code
    tok=$(admin_token)
    scopes=$(jq '[.[] | {name, scope: "/", permissions: {view: true, download: true, modify: true, delete: true, create: true, configured: true}}]' "$QUELLEN")
    code=$(fb_api "$tok" PATCH "/api/users?username=$(uri "$USER_NAME")" "$(jq -n --arg u "$USER_NAME" --argjson s "$scopes" \
        '{which: ["scopes"], data: {username: $u, scopes: $s}}')")
    echo "[dateien] Speicher für den Hauptbenutzer gesetzt (HTTP $code)."
}

# Zugriffsregel für einen Gast: „/“ wird gesperrt, jeder freigegebene Ordner erlaubt -> HTTP-Status
regel_setzen() {
    local tok=$1 quelle=$2 pfad=$3 benutzer=$4 erlaubt=true
    [ "$pfad" = / ] && erlaubt=false
    fb_api "$tok" POST "/api/access?source=$(uri "$quelle")&path=$(uri "$pfad")" \
        "$(jq -n --arg b "$benutzer" --argjson a "$erlaubt" '{allow: $a, ruleCategory: "user", value: $b}')"
}

# Alle Zugriffsregeln eines Gastes auf allen Sticks entfernen (beim Löschen und wenn das Anlegen scheitert)
regeln_entfernen() {
    local tok=$1 benutzer=$2 q t
    while IFS= read -r q; do
        for t in deny allow; do
            fb_api "$tok" DELETE "/api/access?source=$(uri "$q")&path=%2F&ruleType=$t&ruleCategory=user&value=$(uri "$benutzer")&cascade=true" >/dev/null
        done
    done < <(jq -r '.[].name' "$QUELLEN")
}

# Wochenbericht als Textdatei auf dem ersten Stick ablegen (Archiv, im Datei-Manager unter „Wochenberichte“)
wochenbericht_ablegen() {
    local kw text datei
    kw=$(jq -r '.kw // ""' <<<"$1" | tr -cd 'A-Za-z0-9-' | head -c 20)
    text=$(jq -r '.text // ""' <<<"$1" | head -c 20000)
    [ -n "$kw" ] && [ -n "$text" ] || return
    mkdir -p "$MNT/Wochenberichte"
    datei="$MNT/Wochenberichte/Wochenbericht-$kw.txt"
    printf '%s\n' "$text" > "$datei" && echo "[dateien] Wochenbericht abgelegt: Wochenberichte/Wochenbericht-$kw.txt"
}

# Alarm-Logbuch eines Monats als Textdatei auf Stick 1 (Ordner „Logbuch“), z. B. {"aktion":"alarm_archiv","monat":"2026-10"}
# Quelle sind nur die bereinigten Einträge (input_text.logbuch_alarm) – Feuerwehr nur als Ereignis, keine Einsatzdaten.
alarm_archiv() {
    local monat start ende datei daten
    monat=$(jq -r '.monat // ""' <<<"$1" | tr -cd '0-9-' | head -c 7)
    [[ "$monat" =~ ^[0-9]{4}-[0-9]{2}$ ]] || return
    start=$(TZ=Europe/Berlin date -d "$monat-01 00:00" -u +%Y-%m-%dT%H:%M:%SZ)
    ende=$(TZ=Europe/Berlin date -d "$monat-01 +1 month" -u +%Y-%m-%dT%H:%M:%SZ)
    daten=$(curl -s -m 60 -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" \
        "$HA/logbook/$start?entity=input_text.logbuch_alarm&end_time=$ende")
    jq -e 'type == "array"' >/dev/null 2>&1 <<<"$daten" || { echo "[dateien] Alarm-Logbuch $monat nicht abrufbar."; return; }
    mkdir -p "$MNT/Logbuch"
    datei="$MNT/Logbuch/Alarm-Logbuch-$monat.txt"
    {
        echo "Alarm-Logbuch $monat (Home Assistant, ohne Einsatzdaten)"
        echo "================================================"
        jq -r '.[] | select(.message) | "\(.when | sub("\.[0-9]+"; "") | sub("\+00:00$"; "Z") | fromdateiso8601 | strflocaltime("%d.%m.%Y %H:%M"))  \(.message)"' <<<"$daten"
        echo
        echo "Einträge: $(jq '[.[] | select(.message)] | length' <<<"$daten")"
    } > "$datei" && echo "[dateien] Alarm-Logbuch abgelegt: Logbuch/Alarm-Logbuch-$monat.txt"
}

# Ist kjellh.de von außen (über Cloudflare) erreichbar? Für den Feuerwehr-Strecken-Check, kein Webhook-Aufruf.
extern_pruefen() {
    local code
    code=$(curl -s -m 20 -o /dev/null -w '%{http_code}' https://kjellh.de/manifest.json)
    ha_post states/binary_sensor.kjellh_extern_erreichbar "$(jq -n --arg c "$code" --arg z "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{state: (if $c == "200" then "on" else "off" end), attributes: {friendly_name: "kjellh.de von außen erreichbar", device_class: "connectivity", http_status: $c, geprueft: $z}}')"
}

