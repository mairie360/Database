# gosu shipped by the postgres image is built with an old Go toolchain, so Trivy
# blocks the release on stdlib CVEs. Rebuild the same upstream release with a
# current Go and replace it.
FROM golang:1.27-bookworm@sha256:d545147393d9f53226bb60624f0f53a6173493c9d3eb456ec800e15b9152036e AS gosu
ARG GOSU_VERSION=1.19
ARG GOSU_COMMIT=6456aaa0f3c854d199d0f037f068eb97515b7513
ENV CGO_ENABLED=0
RUN set -eux; \
	git clone --depth 1 --branch "$GOSU_VERSION" https://github.com/tianon/gosu.git /src; \
	test "$(git -C /src rev-parse HEAD)" = "$GOSU_COMMIT"; \
	cd /src; \
	go build -trimpath -ldflags '-d -w' -o /gosu .

FROM postgres:18.7-bookworm@sha256:e742a2668255221388004f3a42b6150a2103f5054ab3a4a93ae9e4f01e551c35
# Debian fixed these packages (linux-pam, zstd, zlib, util-linux CVE-2026-53613, glibc
# CVE-2026-136270, shadow-utils CVE-2026-150246: HIGH) after this postgres image was built,
# and no rebuilt postgres image ships the fixes yet, so Trivy blocks the release. Upgrade only
# them: a plain `apt-get upgrade` would also move the PostgreSQL packages off the pinned image.
# Drop this step once the pinned digest carries them (the build then upgrades nothing).
RUN set -eux; \
	apt-get update; \
	apt-get install -y --no-install-recommends --only-upgrade \
		libpam-modules libpam-modules-bin libpam-runtime libpam0g libzstd1 zlib1g zstd \
		bsdutils libblkid1 libmount1 libsmartcols1 libuuid1 mount util-linux util-linux-extra \
		libc-bin libc-l10n libc6 locales \
		login passwd; \
	rm -rf /var/lib/apt/lists/*
COPY --from=gosu /gosu /usr/local/bin/gosu
RUN gosu nobody true
