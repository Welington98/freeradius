FROM debian:trixie-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      freeradius freeradius-utils eapoltest \
      winbind samba-common-bin krb5-user \
      openssl ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && usermod -aG winbindd_priv freerad \
 && rm -f /etc/freeradius/3.0/mods-enabled/eap /etc/freeradius/3.0/mods-enabled/mschap \
 && sed -i 's/^\(\s*\)auth = no$/\1auth = yes/' /etc/freeradius/3.0/radiusd.conf

COPY freeradius/eap /etc/freeradius/3.0/mods-enabled/eap
COPY --chmod=755 entrypoint.sh /usr/local/bin/entrypoint.sh

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["run"]
