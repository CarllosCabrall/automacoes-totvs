#!/usr/bin/env bash
# importa-certificado-pims.sh
#
# Importa o certificado TLS do WebService do ERP (Protheus) no truststore
# cacerts do JDK do TOTVS PIMS Connector, de forma idempotente e auditavel.
#
# Diferencas para o comando manual do PDF:
#   - obtem o certificado direto do endpoint TLS (openssl s_client, com SNI),
#     eliminando navegador -> WinSCP -> copiar/colar;
#   - valida titular, emissor, SAN/hostname, validade e fingerprint SHA-256
#     ANTES de confiar, e exige confirmacao humana (salvo --yes);
#   - faz backup datado do cacerts e rollback automatico em falha;
#   - trata alias ja existente (renovacao): mesmo fingerprint = nada a fazer;
#     fingerprint diferente = so substitui com --force;
#   - nao expoe a senha do keystore na linha de comando quando o JDK suporta
#     -storepass:env (sondado antes; ver --allow-storepass-cmdline);
#   - valida depois (keytool -list/export + fingerprint + teste TLS).
#
# Codigos de saida:
#   0 ok (importado ou ja estava importado) | 2 uso/argumentos
#   3 obtencao/validacao do certificado     | 4 confirmacao recusada/ausente
#   5 falha no keytool/importacao           | 6 falha na validacao pos
#     (6 inclui teste TLS/Java pos falhando, com a importacao MANTIDA)
#   7 ambiente (JDK/keystore/permissoes/senha/lock/symlink)
#
# Revisao Agente 3 (QA/seguranca): trap de interrupcao com rollback, lock
# anti-concorrencia, recusa de symlink nos arquivos de saida, --yes so com
# --expected-fingerprint, cadeia validada (CA/validade) e falha de cadeia
# com rollback, teste TLS com -partial_chain. Ver agente3-revisao-qa.md.
#
# Uso: veja --help e o README.md ao lado deste script.
# NAO execute em producao sem ler o README e confirmar os itens listados la.

set -uo pipefail

# ---------------------------------------------------------------- parametros
URL=""
CLIENTE=""
ALIAS="protheus"
JDK_HOME_ARG=""
KEYSTORE_ARG=""
CERT_FILE_ARG=""
CERTS_DIR="/volume/certs"
PORT_ARG=""
DRY_RUN=0
FORCE=0
ASSUME_YES=0
IMPORT_CHAIN=0
EXPECTED_FP=""
STOREPASS_FILE=""
ALLOW_STOREPASS_CMDLINE=0
WARN_DAYS=30
SKIP_TLS_TEST=0
SKIP_JAVA_TEST=0

# Senha do cacerts: variavel de ambiente ou arquivo protegido.
# O padrao "changeit" e a senha publica de fabrica do cacerts; mesmo assim
# ela nao e impressa em log nem (quando possivel) exposta na linha de comando.
if [[ -z "${CACERTS_STOREPASS:-}" ]]; then
  CACERTS_STOREPASS="changeit"
  STOREPASS_IS_DEFAULT=1
else
  STOREPASS_IS_DEFAULT=0
fi
KEYTOOL_BIN="${KEYTOOL_BIN:-}"   # override p/ testes; normalmente vazio
HOST=""
PORT="443"
KEYTOOL=""
KEYSTORE=""
LOG_FILE=""
BACKUP_FILE=""
KEYSTORE_ORIG_MODE=""
KEYSTORE_ORIG_OWNER=""
CACERTS_MODIFIED=0
TMPDIR_WORK=""
TIMEOUT_CMD=(env)   # 'env' = sem timeout; evita array vazio c/ set -u em bash < 4.4
LEAF_ALREADY=0
VERIFY_LINE=""
POST_TEST_FAILED=0
CHAIN_PARTS=()
CHAIN_FPS=()
CHAIN_SKIP=()
EXPECTED_FP_NORM=""
# Variaveis que injetam opcoes/agentes na JVM do teste Java (e no keytool):
unset JAVA_TOOL_OPTIONS _JAVA_OPTIONS JDK_JAVA_OPTIONS

# Diretorios de instalacao conhecidos (PDF diverge entre os dois).
JDK_CANDIDATES=(
  "/volume/TOTVSAgro/connector/jdk"
  "/volume/TOTVSAgro/totvs_agro_pimsconnector/jdk"
)

usage() {
  cat <<'EOF'
Uso:
  importa-certificado-pims.sh (--url URL | --cliente NOME | --cert-file ARQ)
                              [opcoes]

Origem do certificado (escolha uma):
  --url URL              FLUXO PRINCIPAL: cole a URL do cliente recebida do
                         suporte/chamado (cada cliente tem a sua; ambientes na
                         cloud da TOTVS). Ex.:
                         https://<url-do-cliente>/totvseai/public/ws/EAIService.apw
                         O certificado e obtido do endpoint TLS (host:porta da URL),
                         sem navegador, WinSCP ou pasta manual.
  --cliente NOME         Atalho OPCIONAL: monta o host pelo padrao
                         <nome>.datasul.cloudtotvs.com.br. So use se voce ja
                         confirmou que esse padrao vale p/ este cliente; na
                         duvida, use --url com a URL recebida.
  --cert-file ARQ        Usa um .crt PEM local (offline/teste), sem rede.
                         Combine com --url/--cliente para conferir o hostname.

Opcoes:
  --alias NOME           Alias no cacerts (padrao: protheus)
  --jdk-home DIR         JDK do Connector (padrao: autodetecta os caminhos
                         conhecidos; se houver mais de um, exige esta opcao)
  --keystore ARQ         Caminho do cacerts (padrao: derivado do JDK)
  --certs-dir DIR        Pasta p/ copia do .crt, backup e log (padrao: /volume/certs)
  --port N               Porta TLS (padrao: da URL, ou 443)
  --expected-fingerprint FP
                         Fingerprint SHA-256 esperado (conferido fora de banda);
                         se divergir, aborta. Recomendado na 1a importacao.
  --import-chain         Importa tambem os intermediarios apresentados
                         (aliases <alias>-chain1, -chain2...), validando que
                         sao CA dentro da validade. Padrao: so a folha, como
                         no PDF. Confirmar com o suporte qual e o correto.
  --storepass-file ARQ   Arquivo (permissao 600) com a senha do cacerts.
                         Alternativa: variavel CACERTS_STOREPASS.
                         Sem nenhum dos dois, usa o padrao publico "changeit".
  --allow-storepass-cmdline
                         Permite -storepass na linha de comando se o JDK nao
                         suportar -storepass:env (visivel em ps/historico).
  --warn-days N          Alerta se o certificado expira em <= N dias (padrao 30)
  --skip-tls-test        Nao faz o teste TLS pos-importacao (openssl)
  --skip-java-test       Nao tenta o teste TLS com o Java do proprio JDK
  --dry-run              Mostra o que faria, sem alterar nada
  --force                Permite substituir alias existente com outro certificado
  --yes                  Nao pede confirmacao interativa. EXIGE
                         --expected-fingerprint (conferencia fora de banda):
                         modo nao assistido sem pin de fingerprint e recusado
  -h, --help             Esta ajuda

Exemplos:
  # Conferencia sem alterar nada (recomendado primeiro):
  ./importa-certificado-pims.sh --url https://<url-do-cliente>/... --dry-run

  # Importacao com confirmacao interativa do fingerprint:
  sudo ./importa-certificado-pims.sh --url https://<url-do-cliente>/...

  # Renovacao (alias ja existe com certificado diferente):
  sudo ./importa-certificado-pims.sh --url https://<url-do-cliente>/... --force
EOF
}

# ------------------------------------------------------------------- logging
log() {
  local msg="[$(date '+%Y-%m-%d %H:%M:%S %z')] $*"
  printf '%s\n' "$msg"
  if [[ -n "$LOG_FILE" ]]; then
    printf '%s\n' "$msg" >>"$LOG_FILE" 2>/dev/null || true
  fi
}
warn() { log "AVISO: $*"; }
die() { local code="$1"; shift; log "ERRO: $*"; exit "$code"; }

cleanup() {
  if [[ -n "$TMPDIR_WORK" && -d "$TMPDIR_WORK" ]]; then
    rm -rf "$TMPDIR_WORK"
  fi
}
# Senha so no ambiente do processo keytool, nao exportada p/ todos os filhos.
run_keytool() { CACERTS_STOREPASS="$CACERTS_STOREPASS" "$KEYTOOL" "$@"; }
refuse_symlink() { # $1=caminho $2=rotulo
  [[ -L "$1" ]] && die 7 "$2 e um link simbolico ($1 -> $(readlink "$1" 2>/dev/null)); recusando seguir link em arquivo de saida. Remova-o ou aponte p/ o destino real."
  return 0
}
on_exit() {
  local rc=$?
  trap - EXIT INT TERM
  if [[ "$rc" -ne 0 && "$CACERTS_MODIFIED" -eq 1 ]]; then
    log "Saida com erro/interrupcao (codigo $rc) apos modificar o cacerts; tentando rollback."
    rollback
  fi
  cleanup
  exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

rollback() {
  # Restaura o cacerts a partir do backup, se ja tinhamos mexido nele.
  if [[ "$CACERTS_MODIFIED" -eq 1 && -n "$BACKUP_FILE" && -f "$BACKUP_FILE" ]]; then
    log "Rollback: restaurando $KEYSTORE a partir de $BACKUP_FILE"
    if cp -p "$BACKUP_FILE" "$KEYSTORE"; then
      [[ -n "$KEYSTORE_ORIG_MODE" ]] && chmod "$KEYSTORE_ORIG_MODE" "$KEYSTORE" 2>/dev/null || true
      CACERTS_MODIFIED=0
      if [[ -n "$KEYTOOL" && -x "$KEYTOOL" && "${#STOREPASS_ARGS[@]}" -gt 0 ]] \
         && run_keytool -list -keystore "$KEYSTORE" "${STOREPASS_ARGS[@]}" >/dev/null 2>&1; then
        log "Rollback concluido e verificado (keytool abre o cacerts restaurado)."
      else
        log "Rollback copiou o backup, mas NAO consegui verificar com keytool. Confira manualmente: keytool -list -keystore '$KEYSTORE'"
      fi
    else
      log "ERRO: rollback FALHOU. Restaure manualmente: cp -p '$BACKUP_FILE' '$KEYSTORE'"
    fi
  fi
}
die_rollback() { local code="$1"; shift; log "ERRO: $*"; rollback; exit "$code"; }

# ------------------------------------------------------------------ parsing
while [[ $# -gt 0 ]]; do
  case "$1" in
    --url)        URL="${2:?--url exige valor}"; shift 2 ;;
    --cliente)    CLIENTE="${2:?--cliente exige valor}"; shift 2 ;;
    --alias)      ALIAS="${2:?--alias exige valor}"; shift 2 ;;
    --jdk-home)   JDK_HOME_ARG="${2:?--jdk-home exige valor}"; shift 2 ;;
    --keystore)   KEYSTORE_ARG="${2:?--keystore exige valor}"; shift 2 ;;
    --cert-file)  CERT_FILE_ARG="${2:?--cert-file exige valor}"; shift 2 ;;
    --certs-dir)  CERTS_DIR="${2:?--certs-dir exige valor}"; shift 2 ;;
    --port)       PORT_ARG="${2:?--port exige valor}"; shift 2 ;;
    --expected-fingerprint) EXPECTED_FP="${2:?--expected-fingerprint exige valor}"; shift 2 ;;
    --storepass-file) STOREPASS_FILE="${2:?--storepass-file exige valor}"; shift 2 ;;
    --warn-days)  WARN_DAYS="${2:?--warn-days exige valor}"; shift 2 ;;
    --dry-run)    DRY_RUN=1; shift ;;
    --force)      FORCE=1; shift ;;
    --yes)        ASSUME_YES=1; shift ;;
    --import-chain) IMPORT_CHAIN=1; shift ;;
    --allow-storepass-cmdline) ALLOW_STOREPASS_CMDLINE=1; shift ;;
    --skip-tls-test)  SKIP_TLS_TEST=1; shift ;;
    --skip-java-test) SKIP_JAVA_TEST=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    *) printf 'Argumento desconhecido: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
done

[[ "$ALIAS" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 2 "alias invalido: '$ALIAS' (deve comecar com letra/numero)"
[[ "$WARN_DAYS" =~ ^[0-9]+$ ]] || die 2 "--warn-days deve ser numero: '$WARN_DAYS'"
(( 10#$WARN_DAYS <= 3650 )) || die 2 "--warn-days absurdo: '$WARN_DAYS' (maximo 3650)"
for _p in "$JDK_HOME_ARG" "$KEYSTORE_ARG" "$CERT_FILE_ARG" "$CERTS_DIR" "$STOREPASS_FILE"; do
  [[ "$_p" == -* ]] && die 2 "caminho comecando com '-' nao e aceito: '$_p' (use caminho absoluto ou ./...)"
done
if [[ -n "$EXPECTED_FP" ]]; then
  EXPECTED_FP_NORM="$(printf '%s' "$EXPECTED_FP" | tr -d ': ' | tr '[:lower:]' '[:upper:]')"
  [[ "$EXPECTED_FP_NORM" =~ ^[0-9A-F]{64}$ ]] \
    || die 2 "--expected-fingerprint malformado (esperado SHA-256, 64 hex): '$EXPECTED_FP'"
fi
[[ -n "$KEYTOOL_BIN" ]] && warn "KEYTOOL_BIN definido ($KEYTOOL_BIN): override de TESTE. Nao use em producao; remova-o do ambiente."
if [[ -z "$URL" && -z "$CLIENTE" && -z "$CERT_FILE_ARG" ]]; then
  usage >&2; die 2 "informe --url, --cliente ou --cert-file"
fi
command -v openssl >/dev/null 2>&1 || die 7 "openssl nao encontrado no PATH"

# Senha via arquivo protegido (tem precedencia sobre o padrao).
if [[ -n "$STOREPASS_FILE" ]]; then
  [[ -f "$STOREPASS_FILE" ]] || die 7 "arquivo de senha nao existe: $STOREPASS_FILE"
  perm="$(stat -c '%a' "$STOREPASS_FILE" 2>/dev/null || echo '?')"
  if [[ "$perm" != "600" && "$perm" != "400" ]]; then
    warn "arquivo de senha com permissao $perm (recomendado 600): $STOREPASS_FILE"
  fi
  CACERTS_STOREPASS="$(head -n 1 "$STOREPASS_FILE" | tr -d '\r')"
  [[ -n "$CACERTS_STOREPASS" ]] || die 7 "arquivo de senha vazio: $STOREPASS_FILE"
  STOREPASS_IS_DEFAULT=0
fi
if [[ "$STOREPASS_IS_DEFAULT" -eq 1 ]]; then
  warn "usando a senha padrao publica do cacerts (changeit). Se este ambiente trocou a senha, defina CACERTS_STOREPASS ou --storepass-file."
fi

# ------------------------------------------------------------ host a partir
# da URL ou do nome do cliente
if [[ -n "$URL" ]]; then
  scheme="$(printf '%s' "${URL%%://*}" | tr '[:upper:]' '[:lower:]')"
  rest="${URL#*://}"
  [[ "$rest" != "$URL" && -n "$scheme" ]] || die 2 "URL sem esquema (esperado https://...): $URL"
  if [[ "$scheme" != "https" ]]; then
    if [[ "$scheme" == "http" && -n "$CERT_FILE_ARG" ]]; then
      warn "URL http com --cert-file: usando so o host p/ conferencia; o certificado vem do arquivo."
    else
      die 2 "esquema nao aceito: '$scheme' (esperado https; certificado TLS nao se obtem de http)"
    fi
  fi
  hostport="${rest%%/*}"
  [[ "$hostport" != *"@"* ]] || die 2 "URL com usuario/senha nao e aceita"
  if [[ "$hostport" == *:* ]]; then
    HOST="${hostport%%:*}"; PORT="${hostport##*:}"
  else
    HOST="$hostport"; PORT="443"
  fi
fi
if [[ -n "$CLIENTE" ]]; then
  slug="$(printf '%s' "$CLIENTE" | tr '[:upper:]' '[:lower:]')"
  (( ${#slug} <= 63 )) || die 2 "nome de cliente longo demais p/ rotulo DNS (>63): '$CLIENTE'"
  [[ "$slug" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] \
    || die 2 "nome de cliente invalido p/ montar host: '$CLIENTE' (esperado letras/numeros/hifen)"
  cliente_host="${slug}.datasul.cloudtotvs.com.br"
  if [[ -n "$HOST" && "$HOST" != "$cliente_host" ]]; then
    die 2 "--url (host $HOST) e --cliente (host $cliente_host) divergem; informe so um"
  fi
  HOST="$cliente_host"
  log "Host montado pelo atalho --cliente: $HOST (padrao nao confirmado; confira se e mesmo o host deste cliente - na duvida, use --url)"
fi
[[ -n "$PORT_ARG" ]] && PORT="$PORT_ARG"
[[ "$PORT" =~ ^[0-9]+$ ]] || die 2 "porta invalida: '$PORT'"
(( 10#$PORT >= 1 && 10#$PORT <= 65535 )) || die 2 "porta fora do intervalo 1-65535: '$PORT'"
if [[ -n "$HOST" ]]; then
  HOST="$(printf '%s' "$HOST" | tr '[:upper:]' '[:lower:]')"
  HOST="${HOST%.}"   # FQDN com ponto final equivale ao mesmo host
  [[ "$HOST" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$ ]] \
    || die 2 "host invalido: '$HOST'"
  (( ${#HOST} <= 253 )) || die 2 "host longo demais: '$HOST'"
  log "Endpoint TLS: $HOST:$PORT"
fi

TMPDIR_WORK="$(mktemp -d)" || die 7 "nao consegui criar diretorio temporario"
chmod 700 "$TMPDIR_WORK"
LEAF_PEM="$TMPDIR_WORK/leaf.pem"
CHAIN_PEM="$TMPDIR_WORK/chain.pem"
: >"$CHAIN_PEM"

# ------------------------------------------------------- obter o certificado
if [[ -n "$CERT_FILE_ARG" ]]; then
  [[ -f "$CERT_FILE_ARG" ]] || die 3 "certificado local nao existe: $CERT_FILE_ARG"
  # Extrai o primeiro bloco PEM (folha); blocos seguintes = cadeia, se houver.
  awk -v leaf="$LEAF_PEM" -v chain="$CHAIN_PEM" '
    /-----BEGIN CERTIFICATE-----/ { n++; inside=1 }
    inside { print > (n==1 ? leaf : chain) }
    /-----END CERTIFICATE-----/ { inside=0 }
  ' "$CERT_FILE_ARG"
  [[ -s "$LEAF_PEM" ]] || die 3 "nenhum bloco PEM (BEGIN CERTIFICATE) em $CERT_FILE_ARG (formato DER/.cer nao e aceito; converta antes)"
  log "Certificado obtido de arquivo local: $CERT_FILE_ARG"
else
  [[ -n "$HOST" ]] || die 2 "sem --cert-file, e preciso --url ou --cliente"
  log "Obtendo certificado do endpoint via openssl s_client (SNI: $HOST)..."
  SCLIENT_OUT="$TMPDIR_WORK/s_client.txt"
  # Sem -verify_return_error aqui: o certificado provavelmente ainda NAO e
  # confiavel (e justamente o problema). A validacao e feita abaixo, campo a
  # campo, antes de confiar. O codigo de verificacao reportado e registrado.
  if command -v timeout >/dev/null 2>&1; then TIMEOUT_CMD=(timeout 25); fi
  "${TIMEOUT_CMD[@]}" openssl s_client -connect "$HOST:$PORT" -servername "$HOST" \
      -showcerts </dev/null >"$SCLIENT_OUT" 2>&1
  # s_client nem sempre retorna !=0 em falha; o criterio e ter vindo PEM.
  awk -v leaf="$LEAF_PEM" -v chain="$CHAIN_PEM" '
    /-----BEGIN CERTIFICATE-----/ { n++; inside=1 }
    inside { print > (n==1 ? leaf : chain) }
    /-----END CERTIFICATE-----/ { inside=0 }
  ' "$SCLIENT_OUT"
  if [[ ! -s "$LEAF_PEM" ]]; then
    log "Saida do openssl s_client (ultimas linhas):"
    tail -n 15 "$SCLIENT_OUT" | while IFS= read -r l; do log "  $l"; done
    die 3 "nao obtive certificado de $HOST:$PORT (DNS/rede/firewall/proxy? o servidor exige SNI ou TLS antigo?)"
  fi
  VERIFY_LINE="$(grep -i 'Verify return code' "$SCLIENT_OUT" | tail -n 1 || true)"
  [[ -n "$VERIFY_LINE" ]] && log "openssl reportou: ${VERIFY_LINE# }"
  log "Certificado obtido do endpoint (folha + cadeia apresentada, se houver)."
fi

# ------------------------------------------------------ validar o certificado
x509() { openssl x509 -in "$LEAF_PEM" -noout "$@" 2>/dev/null; }
SUBJECT="$(x509 -subject -nameopt RFC2253)" || die 3 "certificado ilegivel pelo openssl x509"
ISSUER="$(x509 -issuer -nameopt RFC2253)"
SERIAL="$(x509 -serial)"
NOT_BEFORE="$(x509 -startdate)"; NOT_BEFORE="${NOT_BEFORE#notBefore=}"
NOT_AFTER="$(x509 -enddate)";    NOT_AFTER="${NOT_AFTER#notAfter=}"
FINGERPRINT="$(x509 -fingerprint -sha256)"; FINGERPRINT="${FINGERPRINT##*=}"
FP_NORM="$(printf '%s' "$FINGERPRINT" | tr -d ': ' | tr '[:lower:]' '[:upper:]')"

# SANs (DNS): tenta -ext (OpenSSL >= 1.1.1), cai para parse do -text.
SAN_DNS=""
if san_raw="$(openssl x509 -in "$LEAF_PEM" -noout -ext subjectAltName 2>/dev/null)"; then
  SAN_DNS="$(printf '%s' "$san_raw" | tr ',' '\n' | sed -n 's/.*DNS:\([^ ]*\).*/\1/p')"
fi
if [[ -z "$SAN_DNS" ]]; then
  SAN_DNS="$(openssl x509 -in "$LEAF_PEM" -noout -text 2>/dev/null \
    | grep -A1 'Subject Alternative Name' | tail -n 1 \
    | tr ',' '\n' | sed -n 's/.*DNS:\([^ ]*\).*/\1/p')"
fi

log "----- Certificado apresentado (folha) -----"
log "  Titular (subject) : ${SUBJECT#subject=}"
log "  Emissor (issuer)  : ${ISSUER#issuer=}"
log "  Serial            : ${SERIAL#serial=}"
log "  Validade          : $NOT_BEFORE  ate  $NOT_AFTER"
log "  SAN DNS           : $(printf '%s' "$SAN_DNS" | paste -sd' ' - || echo '(nenhum)')"
log "  Fingerprint SHA256: $FINGERPRINT"
if [[ -s "$CHAIN_PEM" ]]; then
  log "  Cadeia apresentada pelo servidor (alem da folha):"
  # Lista titular/emissor de cada bloco da cadeia.
  csplit -s -f "$TMPDIR_WORK/chain-" -b '%02d.pem' "$CHAIN_PEM" \
    '/-----BEGIN CERTIFICATE-----/' '{*}' 2>/dev/null || true
  for part in "$TMPDIR_WORK"/chain-*.pem; do
    [[ -s "$part" ]] || continue
    grep -q 'BEGIN CERTIFICATE' "$part" || continue
    c_subj="$(openssl x509 -in "$part" -noout -subject -nameopt RFC2253 2>/dev/null)"
    c_iss="$(openssl x509 -in "$part" -noout -issuer -nameopt RFC2253 2>/dev/null)"
    c_fp="$(openssl x509 -in "$part" -noout -fingerprint -sha256 2>/dev/null)"
    log "    - ${c_subj#subject=}  (emissor: ${c_iss#issuer=})  ${c_fp}"
    c_fp_val="${c_fp##*=}"
    c_fp_norm="$(printf '%s' "$c_fp_val" | tr -d ': ' | tr '[:lower:]' '[:upper:]')"
    if [[ "$c_fp_norm" == "$FP_NORM" ]]; then
      warn "cadeia apresentada repete a propria folha; ignorando a copia."
      continue
    fi
    if [[ "$IMPORT_CHAIN" -eq 1 ]]; then
      openssl x509 -in "$part" -noout -checkend 0 >/dev/null 2>&1 \
        || die 3 "certificado da cadeia EXPIRADO (${c_subj#subject=}); nao importar cadeia. Corrigir no servidor do ERP."
      openssl x509 -in "$part" -noout -text 2>/dev/null | grep -q 'CA:TRUE' \
        || die 3 "certificado da cadeia nao e CA (sem basicConstraints CA:TRUE): ${c_subj#subject=}. --import-chain so importa CA/intermediario; nao ampliar confianca p/ certificado final alheio."
    fi
    CHAIN_PARTS+=("$part"); CHAIN_FPS+=("$c_fp_val")
  done
else
  log "  Cadeia apresentada: nenhuma (so a folha; comum em certificado autoassinado ou cadeia incompleta no servidor)"
fi
log "-------------------------------------------"
# Algoritmo/chave fracos: Java pode recusar mesmo com a folha no cacerts.
leaf_text="$(openssl x509 -in "$LEAF_PEM" -noout -text 2>/dev/null)"
if printf '%s' "$leaf_text" | grep -qiE 'Signature Algorithm:.*(md5|sha1)'; then
  warn "assinatura fraca (MD5/SHA1) na folha; JVMs atuais podem recusar. Confirmar com o suporte."
fi
rsa_bits="$(printf '%s' "$leaf_text" | sed -n 's/.*Public-Key: (\([0-9]*\) bit).*/\1/p' | head -n 1)"
if [[ "$rsa_bits" =~ ^[0-9]+$ ]] && (( rsa_bits < 2048 )); then
  warn "chave RSA de $rsa_bits bits (<2048); JVMs atuais podem recusar. Confirmar com o suporte."
fi
if [[ "$IMPORT_CHAIN" -eq 1 && "${#CHAIN_PARTS[@]}" -eq 0 ]]; then
  warn "--import-chain pedido, mas o servidor nao apresentou cadeia utilizavel; sera importada so a folha."
fi

# Validade: expirado ou ainda nao vigente = nao importa, nem com --force.
if ! openssl x509 -in "$LEAF_PEM" -noout -checkend 0 >/dev/null 2>&1; then
  die 3 "certificado EXPIRADO (validade ate $NOT_AFTER). Nao importar; o problema e no servidor do ERP."
fi
now_epoch="$(date +%s)"
nb_epoch="$(date -d "$NOT_BEFORE" +%s 2>/dev/null || echo 0)"
na_epoch="$(date -d "$NOT_AFTER" +%s 2>/dev/null || echo 0)"
if [[ "$nb_epoch" -gt 0 && "$now_epoch" -lt "$nb_epoch" ]]; then
  die 3 "certificado ainda nao vigente (inicio $NOT_BEFORE); confira tambem o relogio deste servidor."
fi
if [[ "$na_epoch" -gt 0 ]]; then
  days_left=$(( (na_epoch - now_epoch) / 86400 ))
  log "Validade restante: ~$days_left dia(s)."
  if [[ "$days_left" -le "$WARN_DAYS" ]]; then
    warn "certificado expira em ~$days_left dia(s) (limite de alerta: $WARN_DAYS). Planeje a renovacao; importar a folha quebra na troca."
  fi
fi

# Hostname x SAN (com curinga de um nivel). Sem SAN, cai para CN com aviso.
hostname_matches() {
  local host="$1" pattern="$2"
  if [[ "$pattern" == \*.* ]]; then
    local suffix="${pattern#\*.}"
    [[ "$host" == *".$suffix" ]] || return 1
    local left="${host%.$suffix}"
    [[ "$left" != *.* && -n "$left" ]]
  else
    [[ "$host" == "$pattern" ]]
  fi
}
if [[ -n "$HOST" ]]; then
  matched=0
  while IFS= read -r san; do
    [[ -n "$san" ]] || continue
    if hostname_matches "$HOST" "$san"; then matched=1; break; fi
  done <<<"$SAN_DNS"
  if [[ "$matched" -eq 0 && -z "$SAN_DNS" ]]; then
    cn="$(printf '%s' "$SUBJECT" | sed -n 's/.*CN=\([^,]*\).*/\1/p')"
    if [[ -n "$cn" ]] && hostname_matches "$HOST" "$cn"; then
      matched=1
      warn "certificado sem SAN; hostname confere apenas pelo CN ($cn) - padrao antigo, confirmar com o suporte."
    fi
  fi
  [[ "$matched" -eq 1 ]] || die 3 "hostname $HOST NAO confere com SAN/CN do certificado. Possivel URL/cliente errado - nao importar."
  log "Hostname $HOST confere com o certificado."
else
  warn "sem host conhecido (--cert-file sem --url/--cliente): conferencia de hostname pulada."
fi

# Fingerprint esperado (conferencia fora de banda) - a protecao mais forte.
if [[ -n "$EXPECTED_FP" ]]; then
  [[ "$EXPECTED_FP_NORM" == "$FP_NORM" ]] \
    || die 3 "fingerprint divergente do esperado. Esperado: $EXPECTED_FP | Obtido: $FINGERPRINT. Nao importar."
  log "Fingerprint confere com o esperado."
fi

# ------------------------------------------------- localizar JDK / cacerts
find_cacerts() { # $1 = jdk-home; imprime caminho do cacerts se existir
  local jdk="$1"
  if [[ -f "$jdk/jre/lib/security/cacerts" ]]; then
    printf '%s\n' "$jdk/jre/lib/security/cacerts"      # layout JDK 8
  elif [[ -f "$jdk/lib/security/cacerts" ]]; then
    printf '%s\n' "$jdk/lib/security/cacerts"          # layout JDK 9+
  fi
}

JDK_HOME=""
if [[ -n "$JDK_HOME_ARG" ]]; then
  JDK_HOME="$JDK_HOME_ARG"
elif [[ -z "$KEYSTORE_ARG" ]]; then
  found=()
  for cand in "${JDK_CANDIDATES[@]}"; do
    ks="$(find_cacerts "$cand")"
    [[ -n "$ks" ]] || continue
    real="$(readlink -f "$ks" 2>/dev/null || printf '%s' "$ks")"
    # Deduplica se os dois caminhos apontam p/ o mesmo arquivo (link simbolico).
    already=0
    for f in "${found[@]:-}"; do [[ "${f#*|}" == "$real" ]] && already=1; done
    [[ "$already" -eq 0 ]] && found+=("$cand|$real")
  done
  if [[ "${#found[@]}" -eq 1 ]]; then
    JDK_HOME="${found[0]%%|*}"
    log "JDK autodetectado: $JDK_HOME"
  elif [[ "${#found[@]}" -gt 1 ]]; then
    log "Mais de um JDK/cacerts encontrado; nao vou adivinhar qual o servico usa:"
    for f in "${found[@]}"; do log "  --jdk-home ${f%%|*}   (cacerts: ${f#*|})"; done
    die 7 "informe --jdk-home explicitamente (confirme qual JDK o servico do Connector usa, ex.: ps/systemctl)."
  fi
fi

if [[ -n "$KEYSTORE_ARG" ]]; then
  KEYSTORE="$KEYSTORE_ARG"
elif [[ -n "$JDK_HOME" ]]; then
  KEYSTORE="$(find_cacerts "$JDK_HOME")"
  [[ -n "$KEYSTORE" ]] || die 7 "cacerts nao encontrado sob $JDK_HOME (nem jre/lib/security nem lib/security)"
fi

if [[ -n "$KEYTOOL_BIN" ]]; then
  KEYTOOL="$KEYTOOL_BIN"
elif [[ -n "$JDK_HOME" && -x "$JDK_HOME/bin/keytool" ]]; then
  KEYTOOL="$JDK_HOME/bin/keytool"
else
  KEYTOOL="$(command -v keytool || true)"
  [[ -n "$KEYTOOL" ]] && warn "keytool vindo do PATH ($KEYTOOL), nao do JDK do Connector. Versao/formato podem divergir do cacerts alvo; prefira --jdk-home."
fi

if [[ -z "$KEYSTORE" ]]; then
  if [[ "$DRY_RUN" -eq 1 ]]; then
    warn "nenhum cacerts localizado nos caminhos conhecidos; dry-run segue so com a validacao do certificado."
  else
    die 7 "cacerts nao localizado. Informe --jdk-home ou --keystore (caminhos conhecidos: ${JDK_CANDIDATES[*]})."
  fi
fi
if [[ -n "$KEYSTORE" ]]; then
  log "Keystore alvo: $KEYSTORE"
  log "keytool: ${KEYTOOL:-'(nao encontrado)'}"
  if [[ ! -f "$KEYSTORE" ]]; then
    [[ "$DRY_RUN" -eq 1 ]] && warn "keystore ainda nao existe: $KEYSTORE" \
      || die 7 "keystore nao existe: $KEYSTORE"
  fi
  if [[ -z "$KEYTOOL" || ! -x "$KEYTOOL" ]]; then
    [[ "$DRY_RUN" -eq 1 ]] && warn "keytool nao encontrado; dry-run nao confere o alias." \
      || die 7 "keytool nao encontrado (esperado em $JDK_HOME/bin/keytool ou no PATH)."
  fi
fi

# ------------------------------------------- senha sem expor na cmdline
# Sonda somente-leitura: o JDK aceita -storepass:env? Se nao aceitar (ou a
# senha estiver errada), so cai para linha de comando com opt-in explicito.
STOREPASS_ARGS=()
keytool_ready=0
if [[ -n "$KEYSTORE" && -f "$KEYSTORE" && -n "$KEYTOOL" && -x "$KEYTOOL" ]]; then
  if run_keytool -list -keystore "$KEYSTORE" -storepass:env CACERTS_STOREPASS >/dev/null 2>&1; then
    STOREPASS_ARGS=(-storepass:env CACERTS_STOREPASS)
    keytool_ready=1
    log "Senha do keystore sera passada via ambiente (-storepass:env), fora da linha de comando."
  elif [[ "$ALLOW_STOREPASS_CMDLINE" -eq 1 ]]; then
    # Confirma que ao menos a senha esta certa antes de seguir.
    if run_keytool -list -keystore "$KEYSTORE" -storepass "$CACERTS_STOREPASS" >/dev/null 2>&1; then
      STOREPASS_ARGS=(-storepass "$CACERTS_STOREPASS")
      keytool_ready=1
      warn "JDK nao aceitou -storepass:env; usando -storepass na linha de comando (visivel em ps). Considere atualizar o JDK."
    else
      die 7 "nao consegui abrir o keystore: senha incorreta (padrao changeit nao vale aqui?) ou keystore corrompido."
    fi
  else
    die 7 "nao consegui abrir o keystore com -storepass:env. Causas possiveis: senha diferente do padrao, ou JDK antigo sem suporte a :env. Defina CACERTS_STOREPASS/--storepass-file, ou repita com --allow-storepass-cmdline se aceitar a exposicao."
  fi
fi

kt() { run_keytool "$@" -keystore "$KEYSTORE" "${STOREPASS_ARGS[@]}"; }

# --------------------------------------------- alias ja existe? (idempotencia)
ALIAS_EXISTS=0
EXISTING_FP=""
if [[ "$keytool_ready" -eq 1 ]]; then
  if kt -list -alias "$ALIAS" >/dev/null 2>&1; then
    ALIAS_EXISTS=1
    # Exporta a entrada atual e compara fingerprint (funciona em qualquer JDK,
    # sem depender do formato de saida do -list -v).
    if kt -exportcert -alias "$ALIAS" -rfc -file "$TMPDIR_WORK/existing.pem" >/dev/null 2>&1 \
       && [[ -s "$TMPDIR_WORK/existing.pem" ]]; then
      EXISTING_FP="$(openssl x509 -in "$TMPDIR_WORK/existing.pem" -noout -fingerprint -sha256 2>/dev/null)"
      EXISTING_FP="${EXISTING_FP##*=}"
    fi
    log "Alias '$ALIAS' ja existe no cacerts. Fingerprint atual: ${EXISTING_FP:-'(nao consegui ler)'}"
    existing_norm="$(printf '%s' "$EXISTING_FP" | tr -d ': ' | tr '[:lower:]' '[:upper:]')"
    if [[ -n "$existing_norm" && "$existing_norm" == "$FP_NORM" ]]; then
      if [[ "$IMPORT_CHAIN" -eq 1 && "${#CHAIN_PARTS[@]}" -gt 0 ]]; then
        LEAF_ALREADY=1
        log "Folha ja importada com o alias '$ALIAS'; seguindo apenas p/ a cadeia (--import-chain)."
      else
        log "O certificado apresentado JA esta importado com o alias '$ALIAS'. Nada a fazer (idempotente)."
        exit 0
      fi
    fi
    if [[ "$LEAF_ALREADY" -ne 1 && "$FORCE" -ne 1 && "$DRY_RUN" -ne 1 ]]; then
      die 5 "alias '$ALIAS' ja existe com OUTRO certificado (provavel renovacao). Revise os fingerprints acima e repita com --force para substituir (havera backup)."
    fi
    [[ "$FORCE" -eq 1 && "$LEAF_ALREADY" -ne 1 ]] && log "--force: o alias '$ALIAS' sera substituido (com backup previo)."
  else
    log "Alias '$ALIAS' ainda nao existe no cacerts."
  fi
  # Aliases de cadeia: mesmo fingerprint = pular; diferente sem --force = parar
  # ANTES de mexer (antes: pulava em silencio e saia 0 com cadeia velha).
  if [[ "$IMPORT_CHAIN" -eq 1 && "${#CHAIN_PARTS[@]}" -gt 0 ]]; then
    for i in "${!CHAIN_PARTS[@]}"; do
      chain_alias="${ALIAS}-chain$((i + 1))"
      CHAIN_SKIP[$i]=0
      if kt -list -alias "$chain_alias" >/dev/null 2>&1; then
        chain_existing_fp=""
        if kt -exportcert -alias "$chain_alias" -rfc -file "$TMPDIR_WORK/chain-existing-$i.pem" >/dev/null 2>&1 \
           && [[ -s "$TMPDIR_WORK/chain-existing-$i.pem" ]]; then
          chain_existing_fp="$(openssl x509 -in "$TMPDIR_WORK/chain-existing-$i.pem" -noout -fingerprint -sha256 2>/dev/null)"
          chain_existing_fp="${chain_existing_fp##*=}"
        fi
        ce_norm="$(printf '%s' "$chain_existing_fp" | tr -d ': ' | tr '[:lower:]' '[:upper:]')"
        cw_norm="$(printf '%s' "${CHAIN_FPS[$i]}" | tr -d ': ' | tr '[:lower:]' '[:upper:]')"
        if [[ -n "$ce_norm" && "$ce_norm" == "$cw_norm" ]]; then
          CHAIN_SKIP[$i]=1
          log "Alias de cadeia '$chain_alias' ja tem o mesmo certificado; sera pulado."
        elif [[ "$FORCE" -eq 1 ]]; then
          log "--force: alias de cadeia '$chain_alias' sera substituido (atual: ${chain_existing_fp:-desconhecido} | novo: ${CHAIN_FPS[$i]})."
        elif [[ "$DRY_RUN" -eq 1 ]]; then
          warn "alias de cadeia '$chain_alias' existe com OUTRO certificado; execucao real exigira --force."
        else
          die 5 "alias de cadeia '$chain_alias' ja existe com OUTRO certificado (atual: ${chain_existing_fp:-desconhecido} | apresentado: ${CHAIN_FPS[$i]}). Nada foi alterado; revise e repita com --force se for renovacao legitima."
        fi
      fi
    done
  fi
fi

# ------------------------------------------------------------------- dry-run
if [[ "$DRY_RUN" -eq 1 ]]; then
  log "----- DRY-RUN: nada sera alterado -----"
  log "  Criaria/garantiria: $CERTS_DIR (permissao 750)"
  log "  Salvaria copia do certificado em: $CERTS_DIR/$ALIAS.crt (+ copia datada)"
  log "  Backup do cacerts antes de mexer: ${KEYSTORE:-<cacerts>}.bak-<data-hora>"
  if [[ "$LEAF_ALREADY" -eq 1 ]]; then
    log "  Folha ja importada; importaria apenas a cadeia que falta."
  elif [[ "$ALIAS_EXISTS" -eq 1 ]]; then
    log "  Removeria o alias '$ALIAS' atual e importaria o novo (--force necessario na execucao real)"
  fi
  log "  Importaria: keytool -importcert -trustcacerts -alias $ALIAS -file <folha.pem> -keystore ${KEYSTORE:-<cacerts>} -storepass:env CACERTS_STOREPASS -noprompt"
  log "    (-noprompt so apos a conferencia de fingerprint acima; na execucao real ha confirmacao interativa salvo --yes)"
  [[ "$IMPORT_CHAIN" -eq 1 ]] && log "  Importaria tambem os intermediarios da cadeia (--import-chain)."
  log "  Validaria depois: keytool -list/export + fingerprint, teste TLS openssl${HOST:+ contra $HOST:$PORT}, teste Java se houver javac."
  log "  NAO reinicia servico nenhum - e nao precisa: confirmado que a importacao vale sem restart."
  exit 0
fi

if [[ "$ASSUME_YES" -eq 1 && -z "$EXPECTED_FP" ]]; then
  die 4 "--yes sem --expected-fingerprint recusado: modo nao assistido exige conferencia fora de banda do fingerprint (obtido com o suporte). Sem ele, rode interativamente e confirme o fingerprint exibido: $FINGERPRINT"
fi

# ------------------------------------------------------------- confirmacao
# Nunca confiar sem mostrar o fingerprint: a conferencia acima + esta pergunta
# substituem o "Trust this certificate?" que o -noprompt do PDF pulava.
if [[ "$ASSUME_YES" -ne 1 ]]; then
  if [[ ! -t 0 ]]; then
    die 4 "sem terminal interativo e sem --yes: nao vou confiar no certificado sem confirmacao. Fingerprint: $FINGERPRINT"
  fi
  printf '\nConfiar neste certificado e importa-lo no cacerts?\n'
  printf '  Host.......: %s\n' "${HOST:-(arquivo local)}"
  printf '  Alias......: %s\n' "$ALIAS"
  printf '  Keystore...: %s\n' "$KEYSTORE"
  printf '  Fingerprint: %s\n' "$FINGERPRINT"
  if [[ "$ALIAS_EXISTS" -eq 1 && "$LEAF_ALREADY" -ne 1 ]]; then
    printf '  SUBSTITUICAO: alias ja existe com fingerprint %s\n' "${EXISTING_FP:-desconhecido}"
  fi
  if [[ "$IMPORT_CHAIN" -eq 1 && "${#CHAIN_PARTS[@]}" -gt 0 ]]; then
    printf '  CADEIA: tambem importara %s certificado(s) de CA (confianca ampliada p/ tudo que essa CA emitir).\n' "${#CHAIN_PARTS[@]}"
  fi
  printf 'Confira o fingerprint com o suporte (fora de banda) na primeira vez.\n'
  printf 'Digite "sim" para continuar: '
  read -r answer || answer=""
  case "$(printf '%s' "$answer" | tr '[:upper:]' '[:lower:]')" in
    sim|s|yes|y) log "Confirmacao recebida do operador." ;;
    *) die 4 "confirmacao recusada pelo operador. Nada foi alterado." ;;
  esac
else
  log "--yes: confirmacao interativa dispensada pelo operador. Fingerprint registrado: $FINGERPRINT"
fi

# ------------------------------------------------- preparar pastas e backup
[[ "$keytool_ready" -eq 1 ]] || die 7 "keytool/keystore nao prontos; abortando antes de alterar qualquer coisa."
[[ -w "$KEYSTORE" ]] || die 7 "sem permissao de escrita em $KEYSTORE (rode com sudo/root ou ajuste permissoes)."

if [[ ! -d "$CERTS_DIR" ]]; then
  install -d -m 750 "$CERTS_DIR" || die 7 "nao consegui criar $CERTS_DIR"
  log "Diretorio criado: $CERTS_DIR (750)"
else
  [[ -L "$CERTS_DIR" ]] && warn "$CERTS_DIR e link simbolico p/ $(readlink "$CERTS_DIR" 2>/dev/null); confira se o destino e o esperado."
  certs_perm="$(stat -c '%a' "$CERTS_DIR" 2>/dev/null || echo '?')"
  log "Diretorio de certificados ja existe: $CERTS_DIR (permissao $certs_perm)"
  # Nao altera permissao de diretorio preexistente sem o operador saber.
  if [[ "$certs_perm" =~ ^[0-7]+$ ]] && (( (8#$certs_perm & 8#022) != 0 )); then
    warn "$CERTS_DIR esta gravavel por grupo/outros ($certs_perm); integridade do .crt/backup/log importa - considere 750 dono root."
  fi
fi
LOG_FILE="$CERTS_DIR/importa-certificado-pims.log"
refuse_symlink "$LOG_FILE" "arquivo de log"
if ! touch "$LOG_FILE" 2>/dev/null; then
  warn "nao consegui criar/abrir o log $LOG_FILE; seguindo SEM log em arquivo (so stdout)."
  LOG_FILE=""
else
  chmod 640 "$LOG_FILE" 2>/dev/null || true
fi
log "Inicio da importacao: alias=$ALIAS host=${HOST:-arquivo-local} fingerprint=$FINGERPRINT"
log "Auditoria: operador=$(id -un 2>/dev/null) sudo_user=${SUDO_USER:-'-'} pid=$$ keystore=$KEYSTORE keytool=$KEYTOOL"
log "Auditoria: titular=${SUBJECT#subject=} emissor=${ISSUER#issuer=} validade=$NOT_BEFORE ate $NOT_AFTER SAN=$(printf '%s' "$SAN_DNS" | paste -sd' ' -)"
[[ -n "$VERIFY_LINE" ]] && log "Auditoria: openssl na obtencao: ${VERIFY_LINE# }"
[[ "$ALIAS_EXISTS" -eq 1 ]] && log "Auditoria: alias '$ALIAS' preexistente fingerprint=${EXISTING_FP:-desconhecido} force=$FORCE folha_ja_importada=$LEAF_ALREADY"
# Lock anti-concorrencia: duas execucoes simultaneas no mesmo cacerts se
# atropelariam (backup/delete/import/rollback). flock -n: a segunda para.
LOCK_FILE="$CERTS_DIR/.importa-certificado-pims.lock"
refuse_symlink "$LOCK_FILE" "arquivo de lock"
if command -v flock >/dev/null 2>&1; then
  exec 9>>"$LOCK_FILE" || die 7 "nao consegui abrir o lock $LOCK_FILE"
  chmod 640 "$LOCK_FILE" 2>/dev/null || true
  flock -n 9 || die 7 "outra execucao deste script esta em andamento (lock $LOCK_FILE). Aguarde terminar e rode de novo; nao force."
  log "Lock adquirido: $LOCK_FILE"
else
  warn "flock nao encontrado; sem protecao contra execucoes simultaneas. Nao rode duas vezes ao mesmo tempo."
fi
# Espaco livre p/ backup + reescrita do cacerts pelo keytool.
ks_dir="$(dirname "$KEYSTORE")"
avail_kb="$(df -Pk "$ks_dir" 2>/dev/null | awk 'NR==2 {print $4}')"
ks_kb=$(( ($(stat -c '%s' "$KEYSTORE" 2>/dev/null || echo 0) + 1023) / 1024 ))
if [[ "$avail_kb" =~ ^[0-9]+$ ]] && (( avail_kb < ks_kb * 3 + 1024 )); then
  die 7 "espaco livre insuficiente em $ks_dir (${avail_kb}KB livres; cacerts tem ${ks_kb}KB). Libere espaco antes; nada foi alterado."
fi

STAMP="$(date '+%Y%m%d-%H%M%S')-$$"
BACKUP_FILE="${KEYSTORE}.bak-${STAMP}"
refuse_symlink "$BACKUP_FILE" "backup do cacerts"
[[ -e "$BACKUP_FILE" ]] && die 7 "backup ja existe (colisao de nome): $BACKUP_FILE; nada foi alterado."
KEYSTORE_ORIG_MODE="$(stat -c '%a' "$KEYSTORE" 2>/dev/null || echo 644)"
KEYSTORE_ORIG_OWNER="$(stat -c '%u:%g' "$KEYSTORE" 2>/dev/null || echo '')"
cp -p "$KEYSTORE" "$BACKUP_FILE" || die 7 "falha ao fazer backup do cacerts em $BACKUP_FILE; nada foi alterado."
chmod 640 "$BACKUP_FILE" 2>/dev/null || true
# Backup so vale se abre: prova restaurabilidade e senha antes de mexer.
run_keytool -list -keystore "$BACKUP_FILE" "${STOREPASS_ARGS[@]}" >/dev/null 2>&1 \
  || die 7 "backup criado mas keytool nao abre $BACKUP_FILE; abortando SEM alterar o cacerts. Investigue (disco/permissao/formato)."
log "Backup do cacerts criado e verificado: $BACKUP_FILE"

# Copia do certificado p/ auditoria/reimportacao (publico, sem segredo).
refuse_symlink "$CERTS_DIR/${ALIAS}.crt" "copia do certificado"
refuse_symlink "$CERTS_DIR/${ALIAS}-${STAMP}.crt" "copia datada do certificado"
cp "$LEAF_PEM" "$CERTS_DIR/${ALIAS}-${STAMP}.crt" || die 7 "falha ao salvar copia datada do certificado; cacerts ainda nao foi alterado."
chmod 640 "$CERTS_DIR/${ALIAS}-${STAMP}.crt" 2>/dev/null || true
cp "$LEAF_PEM" "$CERTS_DIR/${ALIAS}.crt" || die 7 "falha ao salvar copia do certificado; cacerts ainda nao foi alterado."
chmod 640 "$CERTS_DIR/${ALIAS}.crt" 2>/dev/null || true
if [[ -s "$CHAIN_PEM" ]]; then
  refuse_symlink "$CERTS_DIR/${ALIAS}-chain-${STAMP}.crt" "copia da cadeia"
  cp "$CHAIN_PEM" "$CERTS_DIR/${ALIAS}-chain-${STAMP}.crt" || die 7 "falha ao salvar copia da cadeia; cacerts ainda nao foi alterado."
  chmod 640 "$CERTS_DIR/${ALIAS}-chain-${STAMP}.crt" 2>/dev/null || true
fi
log "Copia do certificado salva em $CERTS_DIR/${ALIAS}.crt (e versao datada)."

# ------------------------------------------------------------------ importar
CACERTS_MODIFIED=1
if [[ "$LEAF_ALREADY" -eq 1 ]]; then
  log "Folha ja estava importada; nao removendo/reimportando o alias '$ALIAS'."
elif [[ "$ALIAS_EXISTS" -eq 1 ]]; then
  log "Removendo alias '$ALIAS' atual (substituicao com --force)..."
  kt -delete -alias "$ALIAS" >/dev/null 2>&1 \
    || die_rollback 5 "falha ao remover alias '$ALIAS' existente."
fi

if [[ "$LEAF_ALREADY" -ne 1 ]]; then
  log "Importando certificado (keytool -importcert -trustcacerts -alias $ALIAS)..."
  # -noprompt aqui e seguro: fingerprint ja exibido/conferido e confirmado acima.
  if ! kt -importcert -trustcacerts -noprompt -alias "$ALIAS" -file "$LEAF_PEM" >"$TMPDIR_WORK/keytool.out" 2>&1; then
    cat "$TMPDIR_WORK/keytool.out" | while IFS= read -r l; do log "  keytool: $l"; done
    die_rollback 5 "keytool falhou ao importar. Cacerts restaurado do backup."
  fi
  grep -i 'added to keystore\|adicionado' "$TMPDIR_WORK/keytool.out" >/dev/null 2>&1 \
    && log "keytool confirmou a importacao." || log "keytool concluiu sem mensagem padrao; validando a seguir."
fi

# Intermediarios (opcional): falha aqui e falha da operacao pedida, com
# rollback (antes: aviso e saida 0 com cadeia faltando/velha).
if [[ "$IMPORT_CHAIN" -eq 1 && "${#CHAIN_PARTS[@]}" -gt 0 ]]; then
  for i in "${!CHAIN_PARTS[@]}"; do
    chain_alias="${ALIAS}-chain$((i + 1))"
    if [[ "${CHAIN_SKIP[$i]:-0}" -eq 1 ]]; then
      log "Intermediario '$chain_alias' ja estava importado (mesmo fingerprint); pulando."
      continue
    fi
    if kt -list -alias "$chain_alias" >/dev/null 2>&1; then
      # So chega aqui com --force (pre-checagem) ou mudanca concorrente manual.
      [[ "$FORCE" -eq 1 ]] || die_rollback 5 "alias de cadeia '$chain_alias' passou a existir durante a execucao; rollback."
      kt -delete -alias "$chain_alias" >/dev/null 2>&1 \
        || die_rollback 5 "falha ao remover alias de cadeia '$chain_alias' p/ substituicao; rollback."
    fi
    if kt -importcert -trustcacerts -noprompt -alias "$chain_alias" -file "${CHAIN_PARTS[$i]}" >"$TMPDIR_WORK/keytool-chain.out" 2>&1; then
      log "Intermediario importado como '$chain_alias' (fingerprint ${CHAIN_FPS[$i]})."
    else
      cat "$TMPDIR_WORK/keytool-chain.out" | while IFS= read -r l; do log "  keytool: $l"; done
      die_rollback 5 "falha ao importar intermediario '$chain_alias'; rollback completo (folha incluida)."
    fi
  done
fi

# keytool rodando como root pode trocar dono do arquivo; restaura o original.
if [[ -n "$KEYSTORE_ORIG_OWNER" && "$(id -u)" -eq 0 ]]; then
  chown "$KEYSTORE_ORIG_OWNER" "$KEYSTORE" 2>/dev/null || true
fi
chmod "$KEYSTORE_ORIG_MODE" "$KEYSTORE" 2>/dev/null || true

# ---------------------------------------------------------- validacao pos
log "Validacao pos-importacao:"
if ! kt -list -alias "$ALIAS" >"$TMPDIR_WORK/list.out" 2>&1; then
  die_rollback 6 "alias '$ALIAS' nao aparece no keytool -list apos importar."
fi
log "  [ok] keytool -list encontra o alias '$ALIAS'."
if kt -exportcert -alias "$ALIAS" -rfc -file "$TMPDIR_WORK/imported.pem" >/dev/null 2>&1 \
   && [[ -s "$TMPDIR_WORK/imported.pem" ]]; then
  imported_fp="$(openssl x509 -in "$TMPDIR_WORK/imported.pem" -noout -fingerprint -sha256 2>/dev/null)"
  imported_fp="${imported_fp##*=}"
  imported_norm="$(printf '%s' "$imported_fp" | tr -d ': ' | tr '[:lower:]' '[:upper:]')"
  if [[ "$imported_norm" == "$FP_NORM" ]]; then
    log "  [ok] fingerprint no cacerts confere: $imported_fp"
  else
    die_rollback 6 "fingerprint no cacerts ($imported_fp) difere do certificado validado ($FINGERPRINT)."
  fi
else
  die_rollback 6 "nao consegui exportar o alias '$ALIAS' para conferir o fingerprint."
fi

# Teste TLS com openssl usando a folha importada como ancora de confianca.
# Prova que o endpoint apresenta (cadeia ate) este certificado; NAO prova que
# a JVM ja releu o cacerts (isso e o teste Java / Wizard abaixo).
if [[ "$SKIP_TLS_TEST" -eq 0 && -n "$HOST" ]]; then
  # -partial_chain: a folha importada e a ancora; sem isso, folha emitida por
  # CA reprova no openssl mesmo estando correta no cacerts (falso negativo).
  if "${TIMEOUT_CMD[@]}" openssl s_client -connect "$HOST:$PORT" -servername "$HOST" \
       -CAfile "$LEAF_PEM" -partial_chain -verify_hostname "$HOST" -verify_return_error \
       </dev/null >"$TMPDIR_WORK/verify.out" 2>&1; then
    log "  [ok] teste TLS openssl: $HOST:$PORT valida contra o certificado importado."
  else
    POST_TEST_FAILED=1
    warn "teste TLS openssl nao validou (ver detalhes abaixo). A importacao foi mantida, mas a saida sera 6; investigue antes de considerar resolvido."
    grep -iE 'verify|alert|error' "$TMPDIR_WORK/verify.out" | head -n 5 \
      | while IFS= read -r l; do log "       $l"; done
  fi
fi

# Teste com o Java do proprio JDK: abre TLS usando o truststore padrao da JVM
# (o mesmo cacerts). E a prova mais proxima do que o Connector fara - mas uma
# JVM nova. Nao precisa reiniciar o servico apos importar (confirmado).
if [[ "$SKIP_JAVA_TEST" -eq 0 && -n "$HOST" && -n "$JDK_HOME" \
      && -x "$JDK_HOME/bin/java" && -x "$JDK_HOME/bin/javac" ]]; then
  cat >"$TMPDIR_WORK/TestTls.java" <<'JAVA'
import javax.net.ssl.*;
import java.net.*;
import java.io.*;
public class TestTls {
  public static void main(String[] args) throws Exception {
    String host = args[0]; int port = Integer.parseInt(args[1]);
    SSLSocketFactory f = (SSLSocketFactory) SSLSocketFactory.getDefault();
    try (SSLSocket s = (SSLSocket) f.createSocket()) {
      s.connect(new InetSocketAddress(host, port), 10000);
      s.setSoTimeout(10000);
      SSLParameters p = s.getSSLParameters();
      p.setServerNames(java.util.Collections.singletonList(new SNIHostName(host)));
      p.setEndpointIdentificationAlgorithm("HTTPS");
      s.setSSLParameters(p);
      s.startHandshake();
      System.out.println("TLS OK: " + s.getSession().getProtocol()
          + " " + s.getSession().getCipherSuite());
    }
  }
}
JAVA
  if "$JDK_HOME/bin/javac" -d "$TMPDIR_WORK" "$TMPDIR_WORK/TestTls.java" 2>"$TMPDIR_WORK/javac.out" \
     && "$JDK_HOME/bin/java" -cp "$TMPDIR_WORK" TestTls "$HOST" "$PORT" >"$TMPDIR_WORK/java.out" 2>&1; then
    log "  [ok] teste Java (truststore padrao deste JDK): $(cat "$TMPDIR_WORK/java.out")"
  else
    POST_TEST_FAILED=1
    warn "teste Java nao passou (detalhes abaixo); saida sera 6 com a importacao mantida. Pode ser protocolo TLS, hostname ou truststore - nao assuma sucesso so pelo keytool."
    head -n 5 "$TMPDIR_WORK/java.out" "$TMPDIR_WORK/javac.out" 2>/dev/null \
      | while IFS= read -r l; do log "       $l"; done
  fi
elif [[ "$SKIP_JAVA_TEST" -eq 0 && -n "$HOST" ]]; then
  log "  [--] teste Java pulado (javac/java do JDK nao localizados)."
fi

CACERTS_MODIFIED=0   # daqui p/ frente, falha de teste pos NAO desfaz a importacao
log "Importacao concluida: alias=$ALIAS fingerprint=$FINGERPRINT backup=$BACKUP_FILE"
log "PROXIMO PASSO: reexecutar o Wizard de Diagnostico (item WebService do ERP) para validar. Nao precisa reiniciar o servico (confirmado)."
if [[ "$POST_TEST_FAILED" -eq 1 ]]; then
  log "ERRO: validacao pos (teste TLS/Java) falhou; certificado esta no cacerts, mas NAO considere a integracao resolvida. Rode o Wizard e investigue (rede/protocolo/hostname). Repetir o script sai idempotente sem retestar."
  exit 6
fi
exit 0
