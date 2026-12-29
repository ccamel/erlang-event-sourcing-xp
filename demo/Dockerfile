FROM debian:forky-slim@sha256:d337dc50fa1d5493005d8356c64244e64ec221f72204033e93a62845f2358b05 AS debian

FROM erlang:29.1.0.0-alpine@sha256:f675b33f2a96c634374e2424f8dae7c9bedaed81d61638ffb893c984492c0cd7 AS build
RUN apk add --no-cache bash build-base git
WORKDIR /src
COPY rebar.config rebar.lock ./
COPY tools/rebar3_commitlint/ tools/rebar3_commitlint/
COPY apps/es_contract/ apps/es_contract/
COPY apps/es_kernel/ apps/es_kernel/
COPY apps/es_projection/ apps/es_projection/
COPY apps/es_store_ets/ apps/es_store_ets/
COPY apps/es_store_postgres/ apps/es_store_postgres/
COPY apps/es_xp/ apps/es_xp/
ENV ERL_FLAGS="-enable-feature all"
RUN rebar3 compile \
    && mkdir -p /demo/lib \
    && for ebin in _build/default/lib/*/ebin; do \
        app="${ebin%/ebin}"; \
        mkdir "/demo/lib/${app##*/}"; \
        cp -RL "$ebin" "/demo/lib/${app##*/}/"; \
        if [ -f "$app/LICENSE" ]; then \
            printf '\n--- %s ---\n' "${app##*/}" >> /demo/erlang-libraries.txt; \
            cat "$app/LICENSE" >> /demo/erlang-libraries.txt; \
        fi; \
    done

FROM debian AS guest
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        erlang-crypto erlang-observer erlang-ssl erlang-tools \
        fonts-dejavu-core fonts-dejavu-mono foot libxcb-cursor0 xwayland \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --create-home --shell /bin/bash user \
    && mkdir -p /data /run /tmp /usr/local/sbin /usr/lib/kw \
    && printf '%s\n' debian > /usr/lib/kw-distro \
    && printf '%s\n' es-xp > /usr/lib/kw-image
COPY --from=relay --chmod=755 /wlandr /usr/lib/kw/wlandr
COPY --from=relay --chmod=755 /xwayland-satellite /usr/lib/kw/xwayland-satellite
COPY --from=build /demo/lib/ /opt/es-xp/lib/
COPY demo/guest/sys.config /opt/es-xp/sys.config
COPY --chmod=755 demo/guest/es-xp-shell /usr/local/bin/es-xp-shell
COPY --chmod=755 demo/guest/es-xp-desktop /usr/local/bin/es-xp-desktop
COPY --chmod=755 demo/guest/kw-init /usr/local/sbin/kw-init
COPY demo/guest/inittab /etc/inittab
RUN mkdir -p /notices \
    && dpkg-query -W -f='${binary:Package}\t${Version}\t${source:Package}\t${source:Version}\n' > /notices/packages.txt \
    && find /usr/share/doc -name copyright -print | sort \
        | tar -czhf /notices/debian-copyright.tar.gz --files-from=-

FROM debian AS pack
RUN apt-get update \
    && apt-get install -y --no-install-recommends erofs-utils \
    && rm -rf /var/lib/apt/lists/*
COPY --from=guest / /rootfs/
RUN mkdir /out \
    && mkfs.erofs -L kwroot -zzstd,level=8 -T 0 /out/debian.erofs /rootfs

FROM scratch
COPY --from=build /demo/erlang-libraries.txt /notices/
COPY --from=guest /notices/ /notices/
COPY --from=pack /out/debian.erofs /
