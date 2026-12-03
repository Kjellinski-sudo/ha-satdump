FROM debian:trixie-slim

ARG BUILD_ARCH
# FileBrowser Quantum (gepflegter Nachfolger von File Browser) in fester Version,
# geprüft gegen die Prüfsumme der offiziellen Release-Datei
ARG FBQ_VERSION=v2.1.0-stable
ARG FBQ_SHA_ARM64=069259f5b8e2f01c721bbe24a49286866c35d4f3868389a491d73b991d2edffa
ARG FBQ_SHA_AMD64=d63373fdb96c0b466f28a06a87bf4694c78c59cbe1830f8b36b091c9e367687a
ENV DATEIEN_QUANTUM_VERSION=${FBQ_VERSION}

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl jq mount util-linux librsvg2-bin sqlite3 nginx python3 openssh-client \
    && rm -rf /var/lib/apt/lists/* \
    && case "${BUILD_ARCH}" in \
         aarch64) FBQ_ARCH=arm64; FBQ_SHA="${FBQ_SHA_ARM64}" ;; \
         amd64)   FBQ_ARCH=amd64; FBQ_SHA="${FBQ_SHA_AMD64}" ;; \
         *) echo "Nicht unterstützte Architektur: ${BUILD_ARCH}" >&2; exit 1 ;; \
       esac \
    && curl -fsSL -o /usr/local/bin/filebrowser \
         "https://github.com/gtsteffaniak/filebrowser/releases/download/${FBQ_VERSION}/linux-${FBQ_ARCH}-filebrowser" \
    && echo "${FBQ_SHA}  /usr/local/bin/filebrowser" | sha256sum -c - \
    && chmod +x /usr/local/bin/filebrowser

# Design (Neon wie das SecuriPi-Panel) und Logo; PNG-Fassung fürs iPhone-Homescreen-Symbol
COPY neon.css logo.svg /opt/dateien/
RUN rsvg-convert -w 512 -h 512 -b "#070b12" /opt/dateien/logo.svg -o /opt/dateien/logo.png

# Papierkorb-Weiche: nginx vor Quantum, „Löschen“ wird zu „in den Papierkorb verschieben“
COPY nginx.conf /etc/dateien-nginx.conf
COPY papierkorb_weiche.py papierkorb.js /opt/dateien/
RUN nginx -t -c /etc/dateien-nginx.conf && python3 -m py_compile /opt/dateien/papierkorb_weiche.py

COPY run.sh gaeste.sh aktivitaet.sh backup.sh /
RUN chmod +x /run.sh /gaeste.sh /aktivitaet.sh /backup.sh

CMD ["/run.sh"]
