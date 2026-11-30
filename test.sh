#!/bin/bash
# Teste PEAP-MSCHAPv2 ponta a ponta. Uso: ./test.sh <usuario>
set -euo pipefail
user=${1:?uso: $0 <usuario>}
read -rsp "Senha de $user: " pass; echo
# usuário e senha vão por variável de ambiente, fora da linha de comando do host
TEST_USER=$user TEST_PASS=$pass docker compose exec -T -e TEST_USER -e TEST_PASS radius bash -c '
  umask 077; f=$(mktemp); trap "rm -f $f" EXIT
  hex() { printf %s "$1" | od -An -tx1 | tr -d " \n"; }
  cat > "$f" <<CFG
network={
  key_mgmt=WPA-EAP
  eap=PEAP
  identity=$(hex "$TEST_USER")
  password=hash:$(printf %s "$TEST_PASS" | iconv -t utf-16le | openssl dgst -md4 -provider legacy -provider default -r | cut -d" " -f1)
  phase2="auth=MSCHAPV2"
  ca_cert="/certs/ca.pem"
}
CFG
  eapol_test -c "$f" -a 127.0.0.1 -s "$(tr -d "\r\n" < /run/secrets/radius_secret)" | tail -n 20
'
