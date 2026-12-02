FROM debian:trixie-slim

ARG BUILD_ARCH
# go2rtc in fester Version, geprüft gegen die Prüfsumme der Release-Datei (selbst berechnet, v1.9.14)
ARG G2R_VERSION=v1.9.14
ARG G2R_SHA_ARM64=359fabade8a7a51e81a55fe6df6b0ef81764a5e1d63179577534eaaa71904b50
ARG G2R_SHA_AMD64=32d616af226bd731678ffde328b94cfb94e30339bfefc469cfb76323144615a6

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl jq ffmpeg \
    && rm -rf /var/lib/apt/lists/* \
    && case "${BUILD_ARCH}" in \
         aarch64) A=arm64; SHA="${G2R_SHA_ARM64}" ;; \
         amd64)   A=amd64; SHA="${G2R_SHA_AMD64}" ;; \
         *) echo "Nicht unterstützte Architektur: ${BUILD_ARCH}" >&2; exit 1 ;; \
       esac \
    && curl -fsSL -o /usr/local/bin/go2rtc \
         "https://github.com/AlexxIT/go2rtc/releases/download/${G2R_VERSION}/go2rtc_linux_${A}" \
    && echo "${SHA}  /usr/local/bin/go2rtc" | sha256sum -c - \
    && chmod +x /usr/local/bin/go2rtc

COPY run.sh /
RUN chmod +x /run.sh
CMD ["/run.sh"]
