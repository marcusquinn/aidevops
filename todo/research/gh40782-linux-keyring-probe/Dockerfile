FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
	&& apt-get install -y --no-install-recommends \
		dbus dbus-x11 gnome-keyring libsecret-tools systemd procps jq python3 bash ca-certificates coreutils grep \
		gh git \
	&& rm -rf /var/lib/apt/lists/*
RUN useradd -m -s /bin/bash tester
USER tester
