# FreeRADIUS + Samba AD DC (Wi-Fi WPA2/WPA3-Enterprise)

Cliente Wi-Fi → AP/controladora → FreeRADIUS (container) → winbind/ntlm_auth → Samba AD DC

Métodos aceitos: PEAP-MSCHAPv2 e EAP-TTLS/MSCHAPv2.

## Requisitos
- Host Linux com **Docker Engine** (não rootless). Docker Desktop não serve para produção: o tráfego
  passa pela VM e o RADIUS pode não ver o IP real do AP.
- Portas publicadas pelo Docker ignoram regras do UFW. Para restringir a origem, use o firewall da
  rede ou a chain `DOCKER-USER`.
- IP fixo no host, relógio sincronizado por NTP (diferença menor que 5 min para o DC).
- Host alcançando o DC (DNS, Kerberos, LDAP, SMB, RPC). Entrada UDP 1812/1813 liberada só para os APs.
- Portas 1812/1813 livres no host.

## 1. No Samba AD DC
Em **cada DC**, no `[global]` do `smb.conf`:

    ntlm auth = mschapv2-and-ntlmv2-only

Rode `testparm -s` e reinicie o serviço do Samba. Sem isso o DC recusa o MSCHAPv2.

Crie o grupo de acesso e o registro DNS:

    samba-tool group add wifi-users
    samba-tool group addmembers wifi-users <usuario>
    samba-tool dns add <dc> exemplo.lan radius A <ip-do-host> -U Administrator

## 2. Configurar
    cp .env.example .env            # edite
    mkdir -p secrets
    (umask 077; openssl rand -hex 24 > secrets/radius_secret)

O conteúdo de `secrets/radius_secret` é o *shared secret* a cadastrar nos APs.

## 3. Ingressar no domínio e subir
    docker compose build
    docker compose run --rm radius join Administrator   # pede a senha, uma única vez
    docker compose up -d
    docker compose logs -f

A conta de máquina fica em `./data/samba` e os certificados em `./data/certs`.
O `docker compose down -v` não apaga essas pastas. Não as remova (cuidado com `git clean -x`)
e faça backup protegido: elas contêm o segredo da conta de máquina e a chave da CA.

## 4. Testar
    ./test.sh <usuario>      # deve terminar com SUCCESS

Teste também um usuário fora do grupo e uma senha errada: ambos devem dar FAILURE.
O teste usa o cliente `127.0.0.1`.

## 5. UniFi (UDM Pro)
Os caminhos de menu variam conforme a versão do UniFi Network.

1. **Perfil RADIUS** (em geral em Settings > Profiles > RADIUS): crie `AD-RADIUS`, com o IP do
   host Docker, auth 1812, accounting 1813 e o conteúdo de `secrets/radius_secret`.
2. **Wi-Fi** (Settings > WiFi): crie um SSID de teste, ex. `Empresa-Corp`, com segurança
   WPA2 Enterprise e o perfil `AD-RADIUS`.
3. **`.env`**: quem envia as requisições são os **APs**. Coloque em `RADIUS_CLIENTS` a rede de
   gerência deles (e o IP do UDM, se ele também transmitir Wi-Fi ou aparecer como origem).
   Depois rode `docker compose up -d`.
4. **Firewall**: libere UDP 1812/1813 da rede dos APs até o host, principalmente entre VLANs.
5. Reserve IP fixo para o host. Se houver timeout, aumente o tempo limite RADIUS, caso a sua versão permita.

Migre os usuários só depois do piloto. Mantenha o SSID atual durante a transição.

## 6. Clientes
Copie a CA e distribua por GPO ou MDM:

    docker compose cp radius:/certs/ca.pem ./wifi-ca.pem

Configure PEAP/MSCHAPv2, **validação do certificado ligada**, CA acima e nome do servidor igual a
`RADIUS_FQDN`. Sem essa validação, um AP falso captura o hash MSCHAPv2 dos usuários.
Login: `usuario` ou `DOMINIO\usuario` (o formato `usuario@dominio` não está tratado).

## Segurança e manutenção
- MSCHAPv2 é criptograficamente fraco. Para frota gerenciada, o melhor caminho é **EAP-TLS**
  (certificado por dispositivo), que não está configurado aqui.
- O certificado do servidor vale 825 dias. Confira com
  `docker compose exec radius openssl x509 -enddate -noout -in /certs/server.pem`.
- A CA privada fica em `data/certs/ca.key`. Faça backup protegido da pasta `data/`.
- Para usar certificado próprio, coloque `ca.pem`, `server.pem` e `server.key` na pasta `data/certs`.
- `ntlm auth` afeta o domínio: o DC passa a aceitar MSCHAPv2 de membros que o solicitem.
- Para redundância, suba um segundo host com outro `NETBIOS_NAME` e a mesma CA e certificado.

## Diagnóstico
| Sintoma | Verificar |
|---|---|
| `join` falha | `AD_DNS`, `AD_DC`, relógio, permissão da conta |
| `wbinfo -t` falha | conectividade com o DC; refaça o `join` |
| Senha correta é rejeitada | `ntlm auth` em todos os DCs; usuário no grupo |
| Nenhum log ao conectar | firewall, IP do AP em `RADIUS_CLIENTS` |
| Falha no TLS | CA e nome do servidor no cliente |

Debug: `RADIUS_DEBUG=yes` no `.env` e `docker compose up -d`. Volte para `no` depois.
