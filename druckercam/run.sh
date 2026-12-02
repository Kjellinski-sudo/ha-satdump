#!/bin/bash
# Drucker-Webcam: go2rtc holt das Bild nur, solange jemand zuschaut (kein Dauerbetrieb der Kamera).
set -u
OPT=/data/options.json
DEV=$(jq -r '.video_geraet' "$OPT")
RES=$(jq -r '.aufloesung' "$OPT")
FPS=$(jq -r '.bildrate' "$OPT")
W=$(jq -r '.ausgabe_breite' "$OPT")
H=$(jq -r '.ausgabe_hoehe' "$OPT")
ROT=$(jq -r '.drehung' "$OPT")

ROTATE=""
[ "$ROT" != "0" ] && ROTATE="#rotate=${ROT}"

if [ ! -e "$DEV" ]; then
    echo "[druckercam] Kamera $DEV nicht gefunden. Steckt die Webcam im Home-Assistant-Pi?"
    ls -l /dev/video* 2>&1 || true
    sleep 30
    exit 1
fi

cat > /tmp/go2rtc.yaml <<YAML
api:
  listen: ":1984"
  allow_paths: ["/api/frame.jpeg", "/api/stream.mjpeg", "/api/ws", "/api/webrtc"]
rtsp:
  listen: ":8554"
webrtc:
  listen: ""
log:
  level: info
streams:
  drucker: "ffmpeg:device?video=${DEV}&input_format=mjpeg&video_size=${RES}&framerate=${FPS}#video=h264#width=${W}#height=${H}${ROTATE}"
YAML
echo "[druckercam] Start: ${DEV} ${RES}@${FPS} -> ${W}x${H}, Drehung ${ROT}"
exec /usr/local/bin/go2rtc -c /tmp/go2rtc.yaml
