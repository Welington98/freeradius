#!/bin/bash
set -euo pipefail

: "${AD_REALM:?defina AD_REALM no .env}"
: "${AD_WORKGROUP:?defina AD_WORKGROUP no .env}"
: "${AD_DC:?defina AD_DC no .env}"
: "${NETBIOS_NAME:?defina NETBIOS_NAME no .env}"

RADDB=/etc/freeradius/3.0
REALM=${AD_REALM^^}

die() { echo "ERRO: $*" >&2; exit 1; }

[ "${#NETBIOS_NAME}" -le 15 ] || die "NETBIOS_NAME deve ter no máximo 15 caracteres"

cat > /etc/krb5.conf <<KRB
[libdefaults]
    default_realm = ${REALM}
    dns_lookup_realm = false
    dns_lookup_kdc = true
    rdns = false
KRB

cat > /etc/samba/smb.conf <<SMB
[global]
    security = ads
    realm = ${REALM}
    workgroup = ${AD_WORKGROUP}
    netbios name = ${NETBIOS_NAME}
    kerberos method = secrets and keytab

    idmap config * : backend = tdb
    idmap config * : range = 3000-7999
    idmap config ${AD_WORKGROUP} : backend = rid
    idmap config ${AD_WORKGROUP} : range = 10000-999999

    winbind use default domain = no
    winbind enum users = no
    winbind enum groups = no
    load printers = no
    disable spoolss = yes
SMB

# /var/lib/samba é uma pasta do host, que começa vazia
install -d -m 755 /var/lib/samba
install -d -m 700 /var/lib/samba/private

# Ingresso no domínio: comando avulso e interativo, a senha não é gravada.
if [ "${1:-run}" = "join" ]; then
    [ -n "${2:-}" ] || die "uso: join <usuario-admin-do-dominio>"
    net ads join -S "${AD_DC}" -U "$2" --no-dns-updates
    exec net ads testjoin
fi

[ "${1:-run}" = "run" ] || exec "$@"

net ads testjoin >/dev/null 2>&1 \
    || die "fora do domínio. Rode: docker compose run --rm radius join Administrator"

# --- winbind ---
install -d -m 755 /run/samba
install -d -o root -g winbindd_priv -m 750 /var/lib/samba/winbindd_privileged
winbindd --foreground --no-process-group --debug-stdout &
WINBIND_PID=$!

for _ in $(seq 1 30); do
    wbinfo -t >/dev/null 2>&1 && break
    sleep 1
done
wbinfo -t || die "winbind não validou a relação de confiança com o DC"

# --- restrição opcional por grupo do AD ---
GROUP_ARG=""
if [ -n "${AD_WIFI_GROUP:-}" ]; then
    # usa o SID para evitar problemas com espaços e barras no nome do grupo
    SID=$(wbinfo --name-to-sid="${AD_WORKGROUP}\\${AD_WIFI_GROUP}" | awk '{print $1}') \
        || die "grupo '${AD_WIFI_GROUP}' não encontrado no AD"
    GROUP_ARG="--require-membership-of=${SID}"
    echo "Acesso restrito ao grupo ${AD_WIFI_GROUP} (${SID})"
fi

cat > "$RADDB/mods-enabled/mschap" <<MSCHAP
mschap {
	use_mppe = yes
	require_encryption = yes
	require_strong = yes
	with_ntdomain_hack = yes
	ntlm_auth = "/usr/bin/ntlm_auth --request-nt-key --allow-mschapv2 --username=%{%{mschap:User-Name}:-None} --domain=${AD_WORKGROUP} --challenge=%{%{mschap:Challenge}:-00} --nt-response=%{%{mschap:NT-Response}:-00} ${GROUP_ARG}"
	ntlm_auth_timeout = 10
}
MSCHAP

# --- clientes RADIUS (APs / controladora) ---
[ -s /run/secrets/radius_secret ] || die "secrets/radius_secret vazio"
RADIUS_SECRET=$(tr -d '\r\n' < /run/secrets/radius_secret)
[[ "$RADIUS_SECRET" =~ ^[A-Za-z0-9_+=/.-]{16,}$ ]] \
    || die "radius_secret: mínimo 16 caracteres, apenas A-Z a-z 0-9 _ + = / . -"
: "${RADIUS_CLIENTS:?defina RADIUS_CLIENTS no .env}"

(
    umask 027
    {
        i=0
        for net in 127.0.0.1 ${RADIUS_CLIENTS//,/ }; do
            i=$((i + 1))
            printf 'client net%s {\n\tipaddr = %s\n\tsecret = "%s"\n\trequire_message_authenticator = yes\n}\n' \
                "$i" "$net" "$RADIUS_SECRET"
        done
    } > "$RADDB/clients.conf"
)
chgrp freerad "$RADDB/clients.conf"
unset RADIUS_SECRET

# --- certificados: gera CA própria no primeiro boot, se não houver ---
if [ ! -f /certs/server.pem ]; then
    : "${RADIUS_FQDN:?defina RADIUS_FQDN no .env}"
    echo "Gerando CA e certificado do servidor para ${RADIUS_FQDN}"
    (
        umask 077
        cd /certs
        openssl req -x509 -newkey rsa:3072 -nodes -sha256 -days 3650 \
            -subj "/CN=WiFi RADIUS CA ${REALM}" \
            -addext "basicConstraints=critical,CA:TRUE" \
            -addext "keyUsage=critical,keyCertSign,cRLSign" \
            -keyout ca.key -out ca.pem
        openssl req -newkey rsa:2048 -nodes -sha256 \
            -subj "/CN=${RADIUS_FQDN}" -keyout server.key -out server.csr
        openssl x509 -req -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial \
            -sha256 -days 825 -out server.pem -extfile <(printf '%s\n' \
                "basicConstraints=CA:FALSE" \
                "keyUsage=critical,digitalSignature,keyEncipherment" \
                "extendedKeyUsage=serverAuth" \
                "subjectAltName=DNS:${RADIUS_FQDN}")
        rm server.csr
    )
fi
chmod 755 /certs
chmod 644 /certs/ca.pem /certs/server.pem
chgrp freerad /certs/server.key
chmod 640 /certs/server.key

freeradius -XC >/tmp/check.log 2>&1 || { cat /tmp/check.log; die "configuração inválida"; }

DEBUG_ARGS=(-f -l stdout)
[ "${RADIUS_DEBUG:-no}" = "yes" ] && DEBUG_ARGS=(-X)
freeradius "${DEBUG_ARGS[@]}" &
RADIUS_PID=$!

trap 'kill "$RADIUS_PID" "$WINBIND_PID" 2>/dev/null || true; wait; exit 0' TERM INT
# se qualquer um dos dois cair, o container cai e o Docker reinicia
wait -n "$WINBIND_PID" "$RADIUS_PID" || true
die "winbindd ou freeradius encerrou"
