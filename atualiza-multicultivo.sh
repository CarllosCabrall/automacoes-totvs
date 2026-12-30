#!/bin/bash
# atualiza-multicultivo.sh — copiloto interativo de atualização do
# Multicultivo (TOTVS Agro) em Linux/TCLOUD, na VM CORE.
# Versão otimizada (fluxo rápido): link como argumento, padrões
# automáticos sem perguntas e só 2 confirmações digitadas no caminho
# feliz (ATUALIZAR e PARAR-E-INSTALAR). As proteções críticas do
# original foram mantidas; ver OTIMIZACAO-multicultivo.md.
#
# Princípios (arquitetura do Agente 2):
#   - Dry-run (simulação) é o padrão: sem --executar, nada é alterado.
#   - Baixa, valida e descompacta o instalador ANTES de parar o serviço.
#   - Nunca apaga diretórios da aplicação: data/log/tmp são MOVIDOS para
#     backup com timestamp + manifesto (rollback = mover de volta).
#   - O install.sh oficial é respondido pelo operador, guiado por um
#     cartão de respostas. Nenhuma resposta é automatizada.
#   - Nunca pede, lê, guarda ou registra senha. URLs completas não vão
#     para o log (só host, arquivo e hash).
#   - Sucesso só é declarado com evidências (processo, log e URL).
#
# Códigos de saída: ver --ajuda e o README.md.

set -u
set -o pipefail

VERSAO_EXECUTAVEL="1.1.0"

# ---------------------------------------------------------------------------
# Padrões de produção (vindos do PDF; sempre confirmados na tela)
# ---------------------------------------------------------------------------
APP_PADRAO="/volume/TOTVSAgro/totvs_agro_multicultivo"
BASE_PADRAO="/volume/att"
INSTANCIA_PADRAO="standalone"

MODO="simulacao"          # simulacao | executar
RETOMAR_ID=""
MODO_TESTE=0

APP_DIR=""
BASE_DIR="$BASE_PADRAO"
INSTANCIA="$INSTANCIA_PADRAO"
ROTULO=""
URL_INSTALADOR=""
URL_VALIDACAO=""
CHECKSUM_ESPERADO=""
URL_VIA_ARG=0
VALIDACAO_VIA_FLAG=0
APP_DIR_FLAG=""
INSTANCIA_FLAG=""
ROTULO_FLAG=""
CHECKSUM_FLAG=""
INSTALADOR_HOST=""
INSTALADOR_ARQUIVO=""
VERSAO_DETECTADA=""
URL_HASH=""
URL_VALIDACAO_HOST=""
URL_VALIDACAO_INFORMADA="nao"

SERVICE_SCRIPT=""
STANDALONE_DIR=""
RUN_ID=""
RUN_DIR=""
LOG_ARQUIVO=""
ESTADO_ARQUIVO=""
RESULTADO_ARQUIVO=""
BACKUP_DIR=""
INSTALL_SH=""
ZIP_ARQUIVO=""
ZIP_SHA256=""
ZIP_TAMANHO=""
SERVICO_INICIAL="desconhecido"
FASE="INICIADO"
ULTIMA_OK=""
INSTALL_CODIGO=""
ALERTA_START="nao"
LOCK_ADQUIRIDO=0
CHILD_PID=""
INTERROMPENDO=0
ORD_INICIAL=0
RETOMANDO=0
declare -a ALERTAS_PREVOO=()
declare -a ALERTAS_FINAL=()

# Comandos externos (sobrescrevíveis SOMENTE em modo de teste, ver abaixo)
CURL_CMD="curl"
PGREP_CMD="pgrep"
MV_CMD="mv"

# Limites e tempos (padrões de produção)
MIN_ESPACO_KB=3145728        # 3 GiB livres no pré-voo
MIN_ZIP_BYTES=1048576        # tamanho mínimo plausível do ZIP (1 MiB)
MARGEM_KB=1048576            # margem de espaço além do descompactado
DOWNLOAD_MAX_TIME=1800       # segundos por tentativa de download
DOWNLOAD_TENTATIVAS=3
DOWNLOAD_ATRASO=10           # pausa entre tentativas
TIMEOUT_PARADA=120
TIMEOUT_SUBIDA=300
TIMEOUT_URL=600
INTERVALO_URL=10
INTERVALO_POLL=1
TEMPO_ESTABILIDADE=2

# ---------------------------------------------------------------------------
# Modo de teste: injeção de caminhos/comandos fictícios.
# Só é aceito com MULTICULTIVO_MODO_TESTE=1 E todos os caminhos dentro de
# /tmp. Fora disso, qualquer variável de teste presente RECUSA a execução,
# para mock nunca vazar para uma VM real por variável esquecida.
# ---------------------------------------------------------------------------
VARIAVEIS_TESTE=(
  MULTICULTIVO_TESTE_BASE MULTICULTIVO_TESTE_APP MULTICULTIVO_TESTE_CURL
  MULTICULTIVO_TESTE_PGREP MULTICULTIVO_TESTE_MV
  MULTICULTIVO_TESTE_MIN_ESPACO_KB MULTICULTIVO_TESTE_MIN_ZIP_BYTES
  MULTICULTIVO_TESTE_MARGEM_KB MULTICULTIVO_TESTE_DOWNLOAD_MAX_TIME
  MULTICULTIVO_TESTE_DOWNLOAD_ATRASO MULTICULTIVO_TESTE_TIMEOUT_PARADA
  MULTICULTIVO_TESTE_TIMEOUT_SUBIDA MULTICULTIVO_TESTE_TIMEOUT_URL
  MULTICULTIVO_TESTE_INTERVALO_URL MULTICULTIVO_TESTE_INTERVALO_POLL
  MULTICULTIVO_TESTE_TEMPO_ESTABILIDADE
)

erro_uso() {
  printf 'ERRO DE USO: %s\n' "$1" >&2
  printf 'Use --ajuda para ver as opções.\n' >&2
  exit 2
}

validar_inteiro() { # nome valor
  case "$2" in
    ''|*[!0-9]*) erro_uso "valor inválido para $1: '$2' (esperado inteiro >= 0)" ;;
  esac
}
validar_numero() { # nome valor (aceita decimal, ex.: 0.1)
  case "$2" in
    ''|*[!0-9.]*) erro_uso "valor inválido para $1: '$2'" ;;
  esac
}

configurar_modo_teste() {
  local v alguma=0
  for v in "${VARIAVEIS_TESTE[@]}"; do
    if [ -n "${!v:-}" ]; then alguma=1; fi
  done
  if [ "${MULTICULTIVO_MODO_TESTE:-}" != "1" ]; then
    if [ "$alguma" -eq 1 ]; then
      erro_uso "variáveis MULTICULTIVO_TESTE_* presentes sem MULTICULTIVO_MODO_TESTE=1; recusando por segurança"
    fi
    return 0
  fi
  MODO_TESTE=1
  # Caminhos de teste obrigatoriamente dentro de /tmp — pelo caminho
  # canônico, para symlink dentro de /tmp não escapar para fora dele.
  local p canonico
  for p in "${MULTICULTIVO_TESTE_BASE:-}" "${MULTICULTIVO_TESTE_APP:-}" \
           "${MULTICULTIVO_TESTE_CURL:-}" "${MULTICULTIVO_TESTE_PGREP:-}" \
           "${MULTICULTIVO_TESTE_MV:-}"; do
    if [ -n "$p" ]; then
      canonico="$(readlink -m "$p" 2>/dev/null || printf '%s' "$p")"
      case "$canonico" in
        /tmp/*) : ;;
        *) erro_uso "caminho de teste fora de /tmp recusado: $p" ;;
      esac
    fi
  done
  if [ -z "${MULTICULTIVO_TESTE_BASE:-}" ] || [ -z "${MULTICULTIVO_TESTE_APP:-}" ]; then
    erro_uso "modo de teste exige MULTICULTIVO_TESTE_BASE e MULTICULTIVO_TESTE_APP dentro de /tmp"
  fi
  BASE_DIR="$MULTICULTIVO_TESTE_BASE"
  APP_PADRAO="$MULTICULTIVO_TESTE_APP"
  [ -n "${MULTICULTIVO_TESTE_CURL:-}" ]  && CURL_CMD="$MULTICULTIVO_TESTE_CURL"
  [ -n "${MULTICULTIVO_TESTE_PGREP:-}" ] && PGREP_CMD="$MULTICULTIVO_TESTE_PGREP"
  [ -n "${MULTICULTIVO_TESTE_MV:-}" ]    && MV_CMD="$MULTICULTIVO_TESTE_MV"
  if [ -n "${MULTICULTIVO_TESTE_MIN_ESPACO_KB:-}" ]; then
    validar_inteiro MULTICULTIVO_TESTE_MIN_ESPACO_KB "$MULTICULTIVO_TESTE_MIN_ESPACO_KB"
    MIN_ESPACO_KB="$MULTICULTIVO_TESTE_MIN_ESPACO_KB"
  fi
  if [ -n "${MULTICULTIVO_TESTE_MIN_ZIP_BYTES:-}" ]; then
    validar_inteiro MULTICULTIVO_TESTE_MIN_ZIP_BYTES "$MULTICULTIVO_TESTE_MIN_ZIP_BYTES"
    MIN_ZIP_BYTES="$MULTICULTIVO_TESTE_MIN_ZIP_BYTES"
  fi
  if [ -n "${MULTICULTIVO_TESTE_MARGEM_KB:-}" ]; then
    validar_inteiro MULTICULTIVO_TESTE_MARGEM_KB "$MULTICULTIVO_TESTE_MARGEM_KB"
    MARGEM_KB="$MULTICULTIVO_TESTE_MARGEM_KB"
  fi
  if [ -n "${MULTICULTIVO_TESTE_DOWNLOAD_MAX_TIME:-}" ]; then
    validar_inteiro MULTICULTIVO_TESTE_DOWNLOAD_MAX_TIME "$MULTICULTIVO_TESTE_DOWNLOAD_MAX_TIME"
    DOWNLOAD_MAX_TIME="$MULTICULTIVO_TESTE_DOWNLOAD_MAX_TIME"
  fi
  if [ -n "${MULTICULTIVO_TESTE_DOWNLOAD_ATRASO:-}" ]; then
    validar_numero MULTICULTIVO_TESTE_DOWNLOAD_ATRASO "$MULTICULTIVO_TESTE_DOWNLOAD_ATRASO"
    DOWNLOAD_ATRASO="$MULTICULTIVO_TESTE_DOWNLOAD_ATRASO"
  fi
  if [ -n "${MULTICULTIVO_TESTE_TIMEOUT_PARADA:-}" ]; then
    validar_inteiro MULTICULTIVO_TESTE_TIMEOUT_PARADA "$MULTICULTIVO_TESTE_TIMEOUT_PARADA"
    TIMEOUT_PARADA="$MULTICULTIVO_TESTE_TIMEOUT_PARADA"
  fi
  if [ -n "${MULTICULTIVO_TESTE_TIMEOUT_SUBIDA:-}" ]; then
    validar_inteiro MULTICULTIVO_TESTE_TIMEOUT_SUBIDA "$MULTICULTIVO_TESTE_TIMEOUT_SUBIDA"
    TIMEOUT_SUBIDA="$MULTICULTIVO_TESTE_TIMEOUT_SUBIDA"
  fi
  if [ -n "${MULTICULTIVO_TESTE_TIMEOUT_URL:-}" ]; then
    validar_inteiro MULTICULTIVO_TESTE_TIMEOUT_URL "$MULTICULTIVO_TESTE_TIMEOUT_URL"
    TIMEOUT_URL="$MULTICULTIVO_TESTE_TIMEOUT_URL"
  fi
  if [ -n "${MULTICULTIVO_TESTE_INTERVALO_URL:-}" ]; then
    validar_numero MULTICULTIVO_TESTE_INTERVALO_URL "$MULTICULTIVO_TESTE_INTERVALO_URL"
    INTERVALO_URL="$MULTICULTIVO_TESTE_INTERVALO_URL"
  fi
  if [ -n "${MULTICULTIVO_TESTE_INTERVALO_POLL:-}" ]; then
    validar_numero MULTICULTIVO_TESTE_INTERVALO_POLL "$MULTICULTIVO_TESTE_INTERVALO_POLL"
    INTERVALO_POLL="$MULTICULTIVO_TESTE_INTERVALO_POLL"
  fi
  if [ -n "${MULTICULTIVO_TESTE_TEMPO_ESTABILIDADE:-}" ]; then
    validar_numero MULTICULTIVO_TESTE_TEMPO_ESTABILIDADE "$MULTICULTIVO_TESTE_TEMPO_ESTABILIDADE"
    TEMPO_ESTABILIDADE="$MULTICULTIVO_TESTE_TEMPO_ESTABILIDADE"
  fi
}

ajuda() {
  cat <<'EOF'
atualiza-multicultivo.sh — atualização assistida do Multicultivo (TOTVS Agro)
Versão otimizada: link como argumento, padrões automáticos e só
2 confirmações digitadas no caminho feliz.

Uso rápido:
  ./atualiza-multicultivo.sh <link>              Simulação (dry-run): pré-voo
                                                 somente leitura e plano.
                                                 NADA é alterado.
  ./atualiza-multicultivo.sh --executar <link>   Modo real (ainda exige as
                                                 2 confirmações digitadas).
  ./atualiza-multicultivo.sh --url <link>        Idem ao link posicional.
  ./atualiza-multicultivo.sh                     Sem link: pergunta só o link.
  ./atualiza-multicultivo.sh --retomar <id> [--executar] [<link>]
                                                 Retoma execução interrompida
                                                 (link só é preciso se ainda
                                                 falta baixar o instalador).
  ./atualiza-multicultivo.sh --ajuda | --help    Esta ajuda.
  ./atualiza-multicultivo.sh --versao            Versão do executável.

Opções (todas opcionais, nenhuma vira pergunta):
  --chamado <texto>       Rótulo do chamado/ambiente (sem dado sensível).
  --sha256 <hash>         Checksum SHA-256 esperado do ZIP do instalador.
  --validar-url <url>     URL de validação do ambiente ao final.
  --app <caminho>         Diretório da aplicação
                          (padrão: /volume/TOTVSAgro/totvs_agro_multicultivo).
  --instancia <nome>      Nome da instância (padrão: standalone).
  --dry-run               Simulação explícita (é o padrão sem --executar).
  --executar              Modo real.
  Formas --opcao=valor também são aceitas.

Sem perguntas no caminho feliz: diretório e instância usam os padrões
acima (mostrados no resumo para conferência), e checksum/URL de
validação/chamado só entram se passados por flag.

As 2 confirmações digitadas do modo real:
  1. ATUALIZAR          autoriza a preparação (download e validação do
                        ZIP, serviço ainda no ar).
  2. PARAR-E-INSTALAR   uma única confirmação, após o ZIP validado, que
                        declara em conjunto: backup do banco já feito e
                        confirmado fora deste executável, janela aprovada
                        e usuários avisados, parar o WildFly, mover
                        data/log/tmp para backup e abrir o instalador.
                        A tela lista cada item antes de pedir a palavra.
Depois do backup, o cartão de respostas é exibido e basta ENTER para
abrir o install.sh oficial (você responde às telas dele).

Ordem segura: baixar/validar/descompactar o instalador com o serviço NO AR;
só depois, com a 2ª confirmação, parar o WildFly, MOVER data/log/tmp
para backup com timestamp (nada é apagado), abrir o install.sh oficial para
o operador responder, subir e validar (processo, log e URL se informada).

Continuam manuais: backup do banco, respostas do install.sh, decisão da
versão atual, janela/aviso aos usuários e validação final na URL.
Este executável nunca pede senha.
Atenção: link passado como argumento fica no histórico do shell e visível
na lista de processos enquanto o executável roda. Se o link tiver token
sensível, rode sem o link e cole-o na pergunta (ele não é gravado no log).

Códigos de saída:
  0   simulação concluída ou atualização concluída e validada
  2   erro de uso
  3   pré-voo reprovou (nada alterado)
  4   cancelado pelo operador
  5   outra execução em andamento (lock)
  6   download falhou (serviço continua no ar)
  7   ZIP inválido/checksum divergente/conteúdo inseguro (serviço no ar)
  8   parada do serviço não confirmada
  9   backup (movimentação) falhou
  10  instalador retornou erro ou foi interrompido
  11  subida do serviço falhou
  12  validação pós-instalador/subida reprovou
  13  rollback falhou
  20  concluído com alertas ou sem validação de URL (não é sucesso total)
  130 interrompido por sinal (Ctrl+C)
EOF
}

# ---------------------------------------------------------------------------
# Utilidades de tela, log e estado
# ---------------------------------------------------------------------------
agora_iso() { date '+%Y-%m-%dT%H:%M:%S%z'; }
agora_humano() { date '+%Y-%m-%d %H:%M:%S %Z'; }
carimbo() { date '+%Y-%m-%d_%H%M%S'; }

registrar() { # fase mensagem — só log (redigido por construção)
  if [ -n "$LOG_ARQUIVO" ] && [ -d "$RUN_DIR" ]; then
    printf '[%s] [exec=%s] [fase=%s] %s\n' "$(agora_iso)" "$RUN_ID" "$1" "$2" >> "$LOG_ARQUIVO"
  fi
}

msg() { # mensagem — tela + log
  printf '%s\n' "$1"
  registrar "$FASE" "$1"
}

titulo() { # numero texto
  printf '\n============================================================\n'
  printf ' [%s/11] %s\n' "$1" "$2"
  if [ "$MODO_TESTE" -eq 1 ]; then
    printf ' *** MODO TESTE — ambiente simulado, nenhum servidor real ***\n'
  fi
  printf '============================================================\n'
  registrar "$FASE" "Etapa $1/11: $2"
}

sanitizar() { # remove caracteres de controle
  printf '%s' "$1" | tr -d '\000-\037\177'
}

hash_texto() {
  printf '%s' "$1" | sha256sum | awk '{print $1}'
}

extrair_host() { # url -> host[:porta], sem credencial/caminho/query
  local resto="${1#*://}"
  resto="${resto%%/*}"
  resto="${resto%%\?*}"
  resto="${resto##*@}"
  printf '%s' "$resto"
}

extrair_arquivo_url() { # url -> nome do arquivo (decodifica %2F)
  local url="$1" arquivo=""
  case "$url" in
    *file=*)
      arquivo="${url##*file=}"
      arquivo="${arquivo%%&*}"
      ;;
    *)
      arquivo="${url%%\?*}"
      arquivo="${arquivo##*/}"
      ;;
  esac
  arquivo="$(printf '%s' "$arquivo" | sed 's/%2[Ff]/\//g; s/%20/ /g')"
  printf '%s' "${arquivo##*/}"
}

detectar_versao() { # texto -> primeira versão a.b.c.d encontrada
  printf '%s' "$1" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -n 1
}

processo_no_ar() {
  # -F: caminho é texto literal, não regex (metacaractere no caminho não
  # pode casar processo de outro ambiente e gerar sucesso falso).
  "$PGREP_CMD" -F -f -- "$APP_DIR" >/dev/null 2>&1
}

# Nome livre a partir de uma base (preservação nunca cai dentro de
# diretório já existente nem sobrescreve artefato anterior).
nome_unico() { # base
  local candidato="$1" sufixo=1
  while [ -e "$candidato" ] || [ -L "$candidato" ]; do
    sufixo=$((sufixo + 1))
    candidato="$1-$sufixo"
  done
  printf '%s' "$candidato"
}

# Escapa uma URL para o arquivo de config do curl (a URL vai por fd de
# config, nunca no argv, para não aparecer em ps//proc de outros usuários).
escapar_curl_config() { # texto
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

estado_servico_texto() {
  if [ -z "$APP_DIR" ]; then printf 'desconhecido'; return; fi
  if processo_no_ar; then printf 'NO AR'; else printf 'PARADO (processo não detectado)'; fi
}

espaco_livre_kb() { # caminho -> KB livres no ancestral existente
  local caminho="$1"
  while [ ! -e "$caminho" ] && [ "$caminho" != "/" ]; do
    caminho="$(dirname "$caminho")"
  done
  df -P "$caminho" 2>/dev/null | awk 'NR==2 {print $4}'
}

tamanho_bytes() { stat -c '%s' "$1" 2>/dev/null || printf '0'; }

# estado.txt: chave=valor, lido com parser próprio (nunca "source").
estado_gravar() {
  [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ] || return 0
  local tmp
  tmp="$(mktemp "$RUN_DIR/.estado.tmp.XXXXXX" 2>/dev/null)" || {
    printf 'ALERTA: não foi possível gravar o estado em %s\n' "$RUN_DIR" >&2
    return 1
  }
  chmod 600 "$tmp" 2>/dev/null || true
  {
    printf 'run_id=%s\n' "$RUN_ID"
    printf 'fase=%s\n' "$FASE"
    printf 'ultima_ok=%s\n' "$ULTIMA_OK"
    printf 'rotulo=%s\n' "$ROTULO"
    printf 'app=%s\n' "$APP_DIR"
    printf 'instancia=%s\n' "$INSTANCIA"
    printf 'instalador_host=%s\n' "$INSTALADOR_HOST"
    printf 'instalador_arquivo=%s\n' "$INSTALADOR_ARQUIVO"
    printf 'versao_detectada=%s\n' "$VERSAO_DETECTADA"
    printf 'url_hash=%s\n' "$URL_HASH"
    printf 'checksum_esperado=%s\n' "$CHECKSUM_ESPERADO"
    printf 'zip_sha256=%s\n' "$ZIP_SHA256"
    printf 'zip_tamanho=%s\n' "$ZIP_TAMANHO"
    printf 'url_validacao_informada=%s\n' "$URL_VALIDACAO_INFORMADA"
    printf 'url_validacao_host=%s\n' "$URL_VALIDACAO_HOST"
    printf 'servico_inicial=%s\n' "$SERVICO_INICIAL"
    printf 'backup_dir=%s\n' "$BACKUP_DIR"
    printf 'install_sh=%s\n' "$INSTALL_SH"
    printf 'install_codigo=%s\n' "$INSTALL_CODIGO"
    printf 'alerta_start=%s\n' "$ALERTA_START"
    printf 'atualizado_em=%s\n' "$(agora_iso)"
  } > "$tmp" || {
    printf 'ALERTA: falha ao escrever o estado em %s\n' "$tmp" >&2
    return 1
  }
  # mv sobre o destino substitui até um symlink plantado, sem segui-lo.
  mv "$tmp" "$ESTADO_ARQUIVO" || {
    printf 'ALERTA: falha ao publicar o estado em %s\n' "$ESTADO_ARQUIVO" >&2
    return 1
  }
  chmod 600 "$ESTADO_ARQUIVO" 2>/dev/null || true
}

estado_ler() { # arquivo -> preenche variáveis; retorna 1 se ilegível
  local arquivo="$1" chave valor
  [ -f "$arquivo" ] || return 1
  while IFS='=' read -r chave valor || [ -n "$chave" ]; do
    # Estado adulterado não injeta escape de terminal nem controle na tela.
    valor="$(sanitizar "$valor")"
    case "$chave" in
      run_id) RUN_ID="$valor" ;;
      fase) FASE="$valor" ;;
      ultima_ok) ULTIMA_OK="$valor" ;;
      rotulo) ROTULO="$valor" ;;
      app) APP_DIR="$valor" ;;
      instancia) INSTANCIA="$valor" ;;
      instalador_host) INSTALADOR_HOST="$valor" ;;
      instalador_arquivo) INSTALADOR_ARQUIVO="$valor" ;;
      versao_detectada) VERSAO_DETECTADA="$valor" ;;
      url_hash) URL_HASH="$valor" ;;
      checksum_esperado) CHECKSUM_ESPERADO="$valor" ;;
      zip_sha256) ZIP_SHA256="$valor" ;;
      zip_tamanho) ZIP_TAMANHO="$valor" ;;
      url_validacao_informada) URL_VALIDACAO_INFORMADA="$valor" ;;
      url_validacao_host) URL_VALIDACAO_HOST="$valor" ;;
      servico_inicial) SERVICO_INICIAL="$valor" ;;
      backup_dir) BACKUP_DIR="$valor" ;;
      install_sh) INSTALL_SH="$valor" ;;
      install_codigo) INSTALL_CODIGO="$valor" ;;
      alerta_start) ALERTA_START="$valor" ;;
      *) : ;; # chave desconhecida é ignorada, nunca executada
    esac
  done < "$arquivo"
  return 0
}

resultado_gravar() { # desfecho codigo detalhe
  [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ] || return 0
  local tmp
  tmp="$(mktemp "$RUN_DIR/.resultado.tmp.XXXXXX" 2>/dev/null)" || return 1
  chmod 600 "$tmp" 2>/dev/null || true
  {
    printf 'Atualização do Multicultivo — resultado da execução\n'
    printf 'Execução........: %s\n' "$RUN_ID"
    printf 'Data/hora.......: %s\n' "$(agora_humano)"
    printf 'Hostname........: %s\n' "$(hostname 2>/dev/null || printf '?')"
    printf 'Usuário.........: %s (uid %s)\n' "$(id -un 2>/dev/null || printf '?')" "$(id -u 2>/dev/null || printf '?')"
    printf 'Rótulo..........: %s\n' "${ROTULO:-(não informado)}"
    printf 'Aplicação.......: %s\n' "$APP_DIR"
    printf 'Instância.......: %s\n' "$INSTANCIA"
    printf 'Instalador......: %s / %s (versão detectada: %s)\n' \
      "${INSTALADOR_HOST:-?}" "${INSTALADOR_ARQUIVO:-?}" "${VERSAO_DETECTADA:-não detectada}"
    printf 'ZIP SHA-256.....: %s\n' "${ZIP_SHA256:-(não calculado)}"
    printf 'Serviço no início: %s\n' "$SERVICO_INICIAL"
    printf 'Serviço agora...: %s\n' "$(estado_servico_texto)"
    printf 'Fase final......: %s (última fase concluída: %s)\n' "$FASE" "${ULTIMA_OK:-nenhuma}"
    printf 'Backup data/log/tmp: %s\n' "${BACKUP_DIR:-(não realizado)}"
    printf 'Log de auditoria: %s\n' "$LOG_ARQUIVO"
    printf 'DESFECHO........: %s\n' "$1"
    printf 'Código de saída.: %s\n' "$2"
    printf 'Detalhe.........: %s\n' "$3"
    printf '\nLembrete: valide o ambiente acessando a URL e confira a versão.\n'
    printf 'Limpeza de execuções antigas em %s é manual e posterior.\n' "$BASE_DIR"
  } > "$tmp" || return 1
  mv "$tmp" "$RESULTADO_ARQUIVO" || return 1
  chmod 600 "$RESULTADO_ARQUIVO" 2>/dev/null || true
}

# Encerra com desfecho nomeado, gravando estado/resultado quando já existe
# diretório de execução. Nunca declara sucesso fora do desfecho validado.
encerrar() { # codigo desfecho fase_final detalhe
  local codigo="$1" desfecho="$2" fase_final="$3" detalhe="$4"
  FASE="$fase_final"
  printf '\n============================================================\n'
  printf ' RESULTADO: %s\n' "$desfecho"
  printf ' %s\n' "$detalhe"
  printf ' Estado do serviço agora: %s\n' "$(estado_servico_texto)"
  if [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ]; then
    printf ' Diretório da execução: %s\n' "$RUN_DIR"
    printf ' Log: %s\n' "$LOG_ARQUIVO"
    [ -n "$BACKUP_DIR" ] && printf ' Backup de data/log/tmp: %s\n' "$BACKUP_DIR"
    printf ' Para retomar (quando aplicável): %s --retomar %s --executar\n' "$0" "$RUN_ID"
  fi
  printf '============================================================\n'
  registrar "$FASE" "Desfecho: $desfecho (código $codigo). $detalhe"
  estado_gravar
  resultado_gravar "$desfecho" "$codigo" "$detalhe"
  exit "$codigo"
}

# Mata um processo e seus descendentes (sinal só no pai deixaria neto
# órfão rodando — e segurando o fd do lock herdado).
matar_arvore() { # pid sinal
  local filho
  for filho in $(command pgrep -P "$1" 2>/dev/null); do
    matar_arvore "$filho" "$2"
  done
  kill "-$2" "$1" 2>/dev/null || true
}

ao_interromper() {
  if [ "$INTERROMPENDO" -eq 1 ]; then exit 130; fi
  INTERROMPENDO=1
  trap - INT TERM
  if [ -n "$CHILD_PID" ]; then
    matar_arvore "$CHILD_PID" TERM
    # Não sai deixando filho órfão rodando: espera curta e força se preciso.
    local espera=0
    while kill -0 "$CHILD_PID" 2>/dev/null && [ "$espera" -lt 20 ]; do
      sleep 0.1
      espera=$((espera + 1))
    done
    matar_arvore "$CHILD_PID" KILL
  fi
  printf '\n*** INTERROMPIDO pelo operador/sinal. ***\n'
  printf 'Estado do serviço agora: %s\n' "$(estado_servico_texto)"
  if [ -n "$RUN_DIR" ] && [ -d "$RUN_DIR" ]; then
    printf 'Estado gravado em %s para retomada com --retomar %s --executar\n' \
      "$ESTADO_ARQUIVO" "$RUN_ID"
    # Interrupção dentro do instalador preserva a fase: a retomada tem que
    # abrir o menu de contingência, nunca reabrir o instalador direto.
    if [ "$FASE" != "INSTALADOR_EM_EXECUCAO" ]; then
      FASE="INTERROMPIDO"
    fi
    registrar "INTERROMPIDO" "Interrupção por sinal na fase $FASE; última fase concluída: ${ULTIMA_OK:-nenhuma}"
    estado_gravar
    resultado_gravar "INTERROMPIDO" "130" "Interrompido por sinal; retome com --retomar $RUN_ID --executar"
  fi
  exit 130
}
trap ao_interromper INT TERM

# Lê uma resposta sem registrá-la no log. Retorna 1 em EOF.
ler_resposta() { # prompt variavel
  local prompt="$1" var="$2" valor=""
  printf '%s' "$prompt"
  if ! IFS= read -r valor; then
    printf '\n'
    return 1
  fi
  valor="$(sanitizar "$valor")"
  printf -v "$var" '%s' "$valor"
  return 0
}

# Confirmação digitada exata (maiúsculas). Registra QUE foi digitada.
confirmar_palavra() { # palavra prompt
  local palavra="$1" prompt="$2" resposta=""
  if ! ler_resposta "$prompt" resposta; then
    registrar "$FASE" "Confirmação '$palavra' NÃO digitada (EOF)"
    return 1
  fi
  if [ "$resposta" = "$palavra" ]; then
    registrar "$FASE" "Confirmação '$palavra' digitada por $(id -un 2>/dev/null || printf '?') em $(agora_iso)"
    return 0
  fi
  registrar "$FASE" "Confirmação '$palavra' NÃO digitada (resposta diferente)"
  return 1
}

# Sim/não com padrão NÃO (ENTER = não).
perguntar_sim_nao() { # prompt
  local resposta=""
  if ! ler_resposta "$1 [s/N]: " resposta; then
    return 1
  fi
  case "$resposta" in
    s|S|sim|SIM|Sim) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------------------
# Tela 0/1 — abertura e perguntas mínimas
# ---------------------------------------------------------------------------
abertura() {
  printf '============================================================\n'
  printf ' Atualização do Multicultivo (TOTVS Agro) — copiloto v%s\n' "$VERSAO_EXECUTAVEL"
  if [ "$MODO" = "executar" ]; then
    printf ' Modo: EXECUTAR (ainda exige confirmações digitadas)\n'
  else
    printf ' Modo: SIMULAÇÃO (dry-run) — nada será alterado\n'
    printf '        Para executar de verdade: --executar <link-do-instalador>\n'
  fi
  if [ "$MODO_TESTE" -eq 1 ]; then
    printf ' *** MODO TESTE — ambiente simulado, nenhum servidor real ***\n'
  fi
  printf '%s\n' '------------------------------------------------------------'
  printf ' Hostname desta VM : %s\n' "$(hostname 2>/dev/null || printf '?')"
  printf ' Usuário atual     : %s (uid %s)\n' "$(id -un 2>/dev/null || printf '?')" "$(id -u 2>/dev/null || printf '?')"
  printf ' Data/hora         : %s\n' "$(agora_humano)"
  printf '============================================================\n'
  printf ' ATENÇÃO: este procedimento deve rodar na VM CORE do ambiente.\n'
  printf ' Confira o hostname acima. Se esta não for a VM CORE, pare agora (Ctrl+C).\n'
}

url_instalador_valida() { # url
  case "$1" in
    https://*) : ;;
    *) return 1 ;;
  esac
  case "$1" in
    *[[:space:]]*) return 1 ;;
  esac
  [ -n "$(extrair_host "$1")" ]
}

app_formato_valido() { # caminho
  case "$1" in
    /*) : ;;
    *) return 1 ;;
  esac
  case "$1" in
    /|/volume|/etc|/etc/*|/usr|/usr/*|/bin|/bin/*|/sbin|/sbin/*|\
    /proc|/proc/*|/sys|/sys/*|/dev|/dev/*|/boot|/boot/*)
      return 1 ;;
  esac
  # Sem componente . ou .. nem barra dupla: o caminho exibido no resumo
  # tem que ser exatamente o caminho operado (sem travessia disfarçada).
  case "$1" in
    *//*|*/./*|*/.|*/../*|*/..) return 1 ;;
  esac
  return 0
}

instancia_valida() { # nome
  case "$1" in
    ''|.|..|-*|.*) return 1 ;;
  esac
  printf '%s' "$1" | grep -Eq '^[A-Za-z0-9._-]+$'
}

definir_url_instalador() { # preenche host/arquivo/versão/hash (URL não é gravada)
  INSTALADOR_HOST="$(extrair_host "$URL_INSTALADOR")"
  INSTALADOR_ARQUIVO="$(extrair_arquivo_url "$URL_INSTALADOR")"
  VERSAO_DETECTADA="$(detectar_versao "$INSTALADOR_ARQUIVO")"
  [ -z "$VERSAO_DETECTADA" ] && VERSAO_DETECTADA="$(detectar_versao "$URL_INSTALADOR")"
  URL_HASH="$(hash_texto "$URL_INSTALADOR")"
}

perguntar_url_instalador() { # [hash_esperado] — repete até válida ou EOF
  local hash_esperado="${1:-}" tentativas=0
  while [ "$tentativas" -lt 5 ]; do
    tentativas=$((tentativas + 1))
    if ! ler_resposta "URL do instalador (https, cole a URL da versão da vez): " URL_INSTALADOR; then
      encerrar 4 "CANCELADO PELO OPERADOR" "CANCELADO" "URL do instalador não informada (EOF). Nada foi alterado."
    fi
    if ! url_instalador_valida "$URL_INSTALADOR"; then
      printf '  URL inválida: precisa começar com https:// e não conter espaços. Tente de novo.\n'
      continue
    fi
    if [ -n "$hash_esperado" ] && [ "$(hash_texto "$URL_INSTALADOR")" != "$hash_esperado" ]; then
      printf '  Esta URL é diferente da URL da execução que está sendo retomada.\n'
      printf '  Cole a mesma URL ou cancele com Ctrl+C e inicie uma execução nova.\n'
      continue
    fi
    definir_url_instalador
    printf '  Conferência: host=%s arquivo=%s versão detectada=%s\n' \
      "$INSTALADOR_HOST" "$INSTALADOR_ARQUIVO" "${VERSAO_DETECTADA:-não detectada}"
    printf '  (a URL completa não é gravada no log)\n'
    return 0
  done
  encerrar 4 "CANCELADO PELO OPERADOR" "CANCELADO" "URL do instalador não validada após várias tentativas. Nada foi alterado."
}

# Entradas sem perguntas desnecessárias: link veio por argumento ou é a
# única pergunta; diretório/instância usam os padrões (ou --app/--instancia)
# e checksum/URL de validação/chamado só entram por flag. Valor de flag
# inválido é erro de uso imediato (código 2), sem laço de perguntas.
preparar_entradas() {
  titulo 1 "Entradas (padrões automáticos — confira no resumo)"
  ROTULO="$(sanitizar "$ROTULO")"
  ROTULO="${ROTULO:0:120}"
  [ -z "$APP_DIR" ] && APP_DIR="$APP_PADRAO"
  APP_DIR="${APP_DIR%/}"
  if ! app_formato_valido "$APP_DIR"; then
    erro_uso "Caminho inválido para --app: '$APP_DIR' (precisa ser absoluto e não ser diretório de sistema)"
  fi
  [ -z "$INSTANCIA" ] && INSTANCIA="$INSTANCIA_PADRAO"
  if ! instancia_valida "$INSTANCIA"; then
    erro_uso "Instância inválida para --instancia: '$INSTANCIA' (use só letras, números, ponto, hífen e sublinhado)"
  fi
  if [ -n "$CHECKSUM_ESPERADO" ]; then
    CHECKSUM_ESPERADO="$(printf '%s' "$CHECKSUM_ESPERADO" | tr 'A-F' 'a-f')"
    if ! printf '%s' "$CHECKSUM_ESPERADO" | grep -Eq '^[0-9a-f]{64}$'; then
      erro_uso "Checksum inválido para --sha256: precisa ter 64 caracteres hexadecimais"
    fi
  fi
  if [ "$VALIDACAO_VIA_FLAG" -eq 1 ]; then
    case "$URL_VALIDACAO" in
      http://*|https://*) : ;;
      *) erro_uso "URL de validação inválida para --validar-url: precisa começar com http:// ou https://" ;;
    esac
    case "$URL_VALIDACAO" in
      *[[:space:]]*) erro_uso "URL de validação inválida para --validar-url: contém espaço" ;;
    esac
    URL_VALIDACAO_INFORMADA="sim"
    URL_VALIDACAO_HOST="$(extrair_host "$URL_VALIDACAO")"
  else
    URL_VALIDACAO=""
    URL_VALIDACAO_INFORMADA="nao"
    URL_VALIDACAO_HOST=""
  fi
  if [ "$URL_VIA_ARG" -eq 1 ]; then
    if ! url_instalador_valida "$URL_INSTALADOR"; then
      erro_uso "URL inválida: o link do instalador precisa começar com https:// e não conter espaços"
    fi
    definir_url_instalador
    printf '  Link do instalador recebido por argumento (não será perguntado).\n'
    printf '  Conferência: host=%s arquivo=%s versão detectada=%s\n' \
      "$INSTALADOR_HOST" "$INSTALADOR_ARQUIVO" "${VERSAO_DETECTADA:-não detectada}"
    printf '  (a URL completa não é gravada no log)\n'
  else
    perguntar_url_instalador ""
  fi
  printf '  Aplicação (padrão automático): %s\n' "$APP_DIR"
  printf '  Instância (padrão automático): %s\n' "$INSTANCIA"
  printf '  Se algum padrão estiver errado para este ambiente, cancele (Ctrl+C)\n'
  printf '  e rode de novo com --app <caminho> e/ou --instancia <nome>.\n'
  derivar_caminhos
}

derivar_caminhos() {
  SERVICE_SCRIPT="$APP_DIR/wildfly/bin/wildfly-init-standalone.sh"
  STANDALONE_DIR="$APP_DIR/wildfly/standalone"
}

# ---------------------------------------------------------------------------
# Tela 2 — pré-voo somente leitura. Retorna 0, 3 (erro) ou 5 (lock).
# ---------------------------------------------------------------------------
prevoo() {
  titulo 2 "Pré-voo somente leitura (nada é alterado aqui)"
  local erros=0 item caminho livre
  ALERTAS_PREVOO=()
  # Ferramentas
  local ferramenta
  for ferramenta in bash unzip sha256sum flock df du stat mkdir tee grep tail date od awk head cat chmod sleep sed tr dirname basename hostname id find readlink sort uniq mktemp wc; do
    if ! command -v "$ferramenta" >/dev/null 2>&1; then
      printf '  ERRO   ferramenta ausente: %s\n' "$ferramenta"
      erros=$((erros + 1))
    fi
  done
  if [ "$MODO_TESTE" -eq 1 ]; then
    [ -x "$CURL_CMD" ]  || { printf '  ERRO   curl (mock) não executável: %s\n' "$CURL_CMD"; erros=$((erros + 1)); }
    [ -x "$PGREP_CMD" ] || { printf '  ERRO   pgrep (mock) não executável: %s\n' "$PGREP_CMD"; erros=$((erros + 1)); }
    [ -x "$MV_CMD" ]    || { printf '  ERRO   mv (mock) não executável: %s\n' "$MV_CMD"; erros=$((erros + 1)); }
  else
    command -v curl  >/dev/null 2>&1 || { printf '  ERRO   ferramenta ausente: curl\n'; erros=$((erros + 1)); }
    command -v pgrep >/dev/null 2>&1 || { printf '  ERRO   ferramenta ausente: pgrep\n'; erros=$((erros + 1)); }
    command -v mv    >/dev/null 2>&1 || { printf '  ERRO   ferramenta ausente: mv\n'; erros=$((erros + 1)); }
  fi
  [ "$erros" -eq 0 ] && printf '  OK     ferramentas necessárias presentes\n'
  # Caminhos da aplicação
  if [ ! -d "$APP_DIR" ]; then
    printf '  ERRO   diretório da aplicação não existe: %s\n' "$APP_DIR"
    erros=$((erros + 1))
  else
    printf '  OK     aplicação existe: %s\n' "$APP_DIR"
    if [ -x "$SERVICE_SCRIPT" ]; then
      printf '  OK     script de serviço executável: %s\n' "$SERVICE_SCRIPT"
    else
      printf '  ERRO   script de serviço ausente ou sem permissão de execução: %s\n' "$SERVICE_SCRIPT"
      erros=$((erros + 1))
    fi
    if [ -d "$STANDALONE_DIR" ]; then
      printf '  OK     standalone existe: %s\n' "$STANDALONE_DIR"
      for item in data log tmp; do
        caminho="$STANDALONE_DIR/$item"
        if [ -e "$caminho" ]; then
          printf '  OK     standalone/%s existe (%s)\n' "$item" "$(du -sh "$caminho" 2>/dev/null | awk '{print $1}')"
        else
          printf '  ALERTA standalone/%s não existe (será registrado como ausente no backup)\n' "$item"
          ALERTAS_PREVOO+=("standalone/$item ausente")
        fi
      done
    else
      printf '  ERRO   standalone não existe: %s\n' "$STANDALONE_DIR"
      erros=$((erros + 1))
    fi
  fi
  # Base de trabalho e espaço
  if [ -d "$BASE_DIR" ]; then
    if [ -w "$BASE_DIR" ]; then
      printf '  OK     base de trabalho gravável: %s\n' "$BASE_DIR"
    else
      printf '  ERRO   base de trabalho sem permissão de escrita: %s\n' "$BASE_DIR"
      erros=$((erros + 1))
    fi
  else
    printf '  ALERTA base de trabalho ainda não existe (será criada só no modo real): %s\n' "$BASE_DIR"
    ALERTAS_PREVOO+=("base de trabalho será criada: $BASE_DIR")
  fi
  livre="$(espaco_livre_kb "$BASE_DIR")"
  if [ -z "$livre" ]; then
    printf '  ERRO   não foi possível medir o espaço livre em %s\n' "$BASE_DIR"
    erros=$((erros + 1))
  elif [ "$livre" -lt "$MIN_ESPACO_KB" ]; then
    printf '  ERRO   espaço livre insuficiente: %s KB livres, mínimo exigido %s KB\n' "$livre" "$MIN_ESPACO_KB"
    erros=$((erros + 1))
  else
    printf '  OK     espaço livre: %s KB (mínimo do pré-voo: %s KB)\n' "$livre" "$MIN_ESPACO_KB"
  fi
  # Serviço no ar?
  if [ -d "$APP_DIR" ] && processo_no_ar; then
    SERVICO_INICIAL="rodando"
    printf '  OK     processo do WildFly detectado (serviço no ar)\n'
  else
    SERVICO_INICIAL="parado"
    printf '  ALERTA processo do WildFly NÃO detectado (serviço já parado?)\n'
    ALERTAS_PREVOO+=("serviço não detectado no início")
  fi
  # Aplicação e base no mesmo filesystem? (mv entre filesystems copia e
  # apaga a origem: mais lento e não atômico durante o downtime.)
  if [ -d "$STANDALONE_DIR" ]; then
    local base_existente="$BASE_DIR" dev_app dev_base
    while [ ! -e "$base_existente" ] && [ "$base_existente" != "/" ]; do
      base_existente="$(dirname "$base_existente")"
    done
    dev_app="$(stat -c '%d' "$STANDALONE_DIR" 2>/dev/null || printf '?')"
    dev_base="$(stat -c '%d' "$base_existente" 2>/dev/null || printf '?')"
    if [ "$dev_app" != "$dev_base" ]; then
      printf '  ALERTA aplicação e base de trabalho em filesystems diferentes (backup por cópia, não atômico)\n'
      ALERTAS_PREVOO+=("aplicação e base em filesystems diferentes")
    fi
  fi
  # Lock de outra execução?
  local lock_arquivo="$BASE_DIR/.atualiza-multicultivo.lock"
  if [ -L "$lock_arquivo" ] || { [ -e "$lock_arquivo" ] && [ ! -f "$lock_arquivo" ]; }; then
    printf '  ERRO   arquivo de lock é link simbólico ou não é arquivo regular; recusando: %s\n' "$lock_arquivo"
    return 5
  fi
  if [ -f "$lock_arquivo" ]; then
    if ! ( exec 8<"$lock_arquivo"; flock -n 8 ) 2>/dev/null; then
      printf '  ERRO   outra execução em andamento (lock ocupado):\n'
      sed 's/^/           /' "$lock_arquivo" 2>/dev/null || true
      return 5
    fi
    printf '  OK     lock livre\n'
  else
    printf '  OK     lock livre (nenhuma execução ativa registrada)\n'
  fi
  # Execuções anteriores
  local anterior fase_anterior mostradas=0
  if [ -d "$BASE_DIR" ]; then
    for anterior in "$BASE_DIR"/atualizacao-*; do
      [ -d "$anterior" ] || continue
      mostradas=$((mostradas + 1))
      [ "$mostradas" -le 5 ] || continue
      fase_anterior="$(grep -m1 '^fase=' "$anterior/estado.txt" 2>/dev/null | cut -d= -f2-)"
      printf '  INFO   execução anterior: %s (fase: %s)\n' "$(basename "$anterior")" "${fase_anterior:-desconhecida}"
    done
  fi
  if [ "$erros" -gt 0 ]; then
    printf 'Pré-voo reprovou com %s erro(s). Nada foi alterado.\n' "$erros"
    return 3
  fi
  printf 'Pré-voo aprovado%s.\n' "$([ "${#ALERTAS_PREVOO[@]}" -gt 0 ] && printf ' com alertas' || printf '')"
  return 0
}

resumo_e_plano() {
  titulo 3 "Resumo — confira antes de confirmar"
  printf '  VM (hostname)        : %s\n' "$(hostname 2>/dev/null || printf '?')"
  printf '  Rótulo               : %s\n' "${ROTULO:-(não informado)}"
  printf '  Aplicação            : %s\n' "$APP_DIR"
  printf '  Instância            : %s\n' "$INSTANCIA"
  printf '  Instalador           : %s / %s (versão detectada: %s)\n' \
    "${INSTALADOR_HOST:-?}" "${INSTALADOR_ARQUIVO:-?}" "${VERSAO_DETECTADA:-não detectada}"
  printf '  Checksum esperado    : %s\n' "$([ -n "$CHECKSUM_ESPERADO" ] && printf 'informado' || printf 'não informado')"
  if [ "$URL_VALIDACAO_INFORMADA" = "sim" ] && [ "$RETOMANDO" -eq 1 ] && [ "$VALIDACAO_VIA_FLAG" -eq 0 ]; then
    printf '  URL de validação     : foi informada na execução original, mas não fica gravada;\n'
    printf '                         sem --validar-url nesta retomada, o final fica sem validação de URL\n'
  elif [ "$URL_VALIDACAO_INFORMADA" = "sim" ]; then
    printf '  URL de validação     : informada (host %s)\n' "$URL_VALIDACAO_HOST"
  else
    printf '  URL de validação     : não informada — validação manual pendente ao final\n'
  fi
  if [ "$RETOMANDO" -eq 1 ]; then
    printf '  Execução retomada    : %s (última fase concluída: %s)\n' "$RUN_ID" "${ULTIMA_OK:-nenhuma}"
  else
    printf '  Diretório da execução: %s/atualizacao-<data-hora>\n' "$BASE_DIR"
  fi
  if [ "${#ALERTAS_PREVOO[@]}" -gt 0 ]; then
    printf '  Alertas do pré-voo   :\n'
    local a
    for a in "${ALERTAS_PREVOO[@]}"; do printf '    - %s\n' "$a"; done
  else
    printf '  Alertas do pré-voo   : nenhum\n'
  fi
  cat <<EOF

  O QUE VAI ACONTECER, NESTA ORDEM:
   1. Baixar e validar o ZIP (serviço CONTINUA NO AR).
   2. Descompactar em diretório novo e conferir o install.sh.
   3. PARAR e pedir nova confirmação antes de parar o serviço.
   4. Só então: parar o WildFly, MOVER data/log/tmp para backup
      com timestamp (nada é apagado), rodar o install.sh com você
      respondendo às telas, subir o serviço e validar.
EOF
  if [ "$MODO" != "executar" ]; then
    cat <<EOF

  PLANO (simulação — comandos que SERIAM executados; URLs omitidas por redação):
   mkdir -p $BASE_DIR/atualizacao-<data-hora>   (permissão 700, com lock)
   $CURL_CMD --fail --location --proto '=https' --proto-redir '=https' \\
       --connect-timeout 30 --max-time $DOWNLOAD_MAX_TIME --progress-bar \\
       --config <fd com a URL, fora do argv> -o <execução>/installer.zip.part
       (no máximo $DOWNLOAD_TENTATIVAS tentativas; depois renomeia .part -> installer.zip)
   unzip -t <execução>/installer.zip   + assinatura PK + SHA-256 + anti zip-slip
   unzip -q <execução>/installer.zip -d <execução>/extraido
   --- 2ª confirmação digitada: PARAR-E-INSTALAR (backup do banco +
       janela + parar + backup de data/log/tmp + instalar) ---
   bash $SERVICE_SCRIPT stop   (e confirmar que o processo sumiu)
   mv $STANDALONE_DIR/data <execução>/backup-standalone-<data-hora>/data
   mv $STANDALONE_DIR/log  <execução>/backup-standalone-<data-hora>/log
   mv $STANDALONE_DIR/tmp  <execução>/backup-standalone-<data-hora>/tmp
   --- cartão de respostas + ENTER; você responde ao install.sh ---
   ./install.sh   (em <execução>/extraido, manual e guiado)
   bash $SERVICE_SCRIPT start  (e validar processo, log novo e URL se informada)

  SIMULAÇÃO: nenhum comando acima foi executado. Nada foi alterado.
EOF
  fi
}

# ---------------------------------------------------------------------------
# Lock e preparação da execução (só no modo real, após confirmação)
# ---------------------------------------------------------------------------
adquirir_lock() {
  umask 077
  if ! mkdir -p "$BASE_DIR"; then
    encerrar 3 "FALHA ANTES DA PARADA" "FALHA_PREPARACAO" \
      "Não foi possível criar a base de trabalho $BASE_DIR. Serviço não foi tocado."
  fi
  local lock_arquivo="$BASE_DIR/.atualiza-multicultivo.lock"
  # Symlink plantado no lock truncaria o alvo ao gravar o dono: recusar.
  if [ -L "$lock_arquivo" ] || { [ -e "$lock_arquivo" ] && [ ! -f "$lock_arquivo" ]; }; then
    printf 'ERRO: arquivo de lock é link simbólico ou não é arquivo regular; recusando: %s\n' "$lock_arquivo"
    printf 'Confira manualmente o que é esse arquivo antes de qualquer execução.\n'
    exit 5
  fi
  exec 9>>"$lock_arquivo"
  if ! flock -n 9; then
    printf 'ERRO: outra execução está em andamento (lock ocupado):\n'
    sed 's/^/  /' "$lock_arquivo" 2>/dev/null || true
    printf 'Se ninguém estiver atualizando, o lock pode estar órfão: confirme\n'
    printf 'manualmente e remova %s — este executável nunca remove lock sozinho.\n' "$lock_arquivo"
    exit 5
  fi
  LOCK_ADQUIRIDO=1
  printf 'pid=%s\nhostname=%s\nusuario=%s\ninicio=%s\nexecucao=%s\n' \
    "$$" "$(hostname 2>/dev/null || printf '?')" \
    "$(id -un 2>/dev/null || printf '?')" "$(agora_iso)" "${RUN_ID:-nova}" \
    > "$lock_arquivo"
  chmod 600 "$lock_arquivo" 2>/dev/null || true
}

preparar_execucao_nova() {
  adquirir_lock
  local base_id="atualizacao-$(carimbo)" sufixo=1
  RUN_ID="$base_id"
  while [ -e "$BASE_DIR/$RUN_ID" ]; do
    sufixo=$((sufixo + 1))
    RUN_ID="$base_id-$sufixo"
  done
  RUN_DIR="$BASE_DIR/$RUN_ID"
  if ! mkdir "$RUN_DIR"; then
    encerrar 3 "FALHA ANTES DA PARADA" "FALHA_PREPARACAO" \
      "Não foi possível criar o diretório da execução $RUN_DIR. Serviço não foi tocado."
  fi
  chmod 700 "$RUN_DIR"
  LOG_ARQUIVO="$RUN_DIR/auditoria.log"
  ESTADO_ARQUIVO="$RUN_DIR/estado.txt"
  RESULTADO_ARQUIVO="$RUN_DIR/resultado.txt"
  ZIP_ARQUIVO="$RUN_DIR/installer.zip"
  : >> "$LOG_ARQUIVO"; chmod 600 "$LOG_ARQUIVO"
  FASE="PREVOO_OK"; ULTIMA_OK="PREVOO_OK"
  registrar "INICIO" "Confirmação 'ATUALIZAR' digitada por $(id -un 2>/dev/null || printf '?') (registrada na abertura do log)"
  registrar "INICIO" "Executável v$VERSAO_EXECUTAVEL modo=executar hostname=$(hostname 2>/dev/null || printf '?') usuario=$(id -un 2>/dev/null || printf '?') uid=$(id -u 2>/dev/null || printf '?')"
  registrar "INICIO" "Aplicação=$APP_DIR instância=$INSTANCIA instalador=$INSTALADOR_HOST/$INSTALADOR_ARQUIVO versão_detectada=${VERSAO_DETECTADA:-?} url_hash=$URL_HASH checksum_esperado=$([ -n "$CHECKSUM_ESPERADO" ] && printf 'informado' || printf 'não informado') url_validacao_host=${URL_VALIDACAO_HOST:-não informada} servico_inicial=$SERVICO_INICIAL"
  estado_gravar
  msg "Diretório da execução: $RUN_DIR"
  msg "Log de auditoria: $LOG_ARQUIVO"
}

preparar_retomada() {
  adquirir_lock
  LOG_ARQUIVO="$RUN_DIR/auditoria.log"
  ESTADO_ARQUIVO="$RUN_DIR/estado.txt"
  RESULTADO_ARQUIVO="$RUN_DIR/resultado.txt"
  ZIP_ARQUIVO="$RUN_DIR/installer.zip"
  : >> "$LOG_ARQUIVO"; chmod 600 "$LOG_ARQUIVO" 2>/dev/null || true
  registrar "RETOMADA" "Confirmação 'RETOMAR' digitada por $(id -un 2>/dev/null || printf '?'); fase anterior=$FASE última_ok=${ULTIMA_OK:-nenhuma}"
  msg "Retomando execução $RUN_ID em $RUN_DIR"
}

# ---------------------------------------------------------------------------
# Fase B — download com limites (serviço ainda no ar)
# ---------------------------------------------------------------------------
baixar_instalador() {
  titulo 4 "Download do instalador (serviço continua no ar)"
  FASE="DOWNLOAD"; estado_gravar
  local part="$RUN_DIR/installer.zip.part" tentativa=1 codigo=0 inicio fim
  inicio="$(date +%s)"
  if [ -f "$ZIP_ARQUIVO" ] && [ "$ORD_INICIAL" -lt 2 ]; then
    # ZIP de tentativa anterior inválida: preserva movendo, nunca apaga.
    local preservado
    preservado="$(nome_unico "$RUN_DIR/installer-invalido-$(carimbo).zip")"
    mv "$ZIP_ARQUIVO" "$preservado"
    msg "ZIP anterior preservado como $preservado; baixando novamente."
  fi
  while [ "$tentativa" -le "$DOWNLOAD_TENTATIVAS" ]; do
    # --proto/--proto-redir: redirect não rebaixa https nem foge p/ outro
    # protocolo. A URL vai por --config em fd, fora do argv (ps).
    local -a args=(--fail --location --proto '=https' --proto-redir '=https'
                   --connect-timeout 30 --max-time "$DOWNLOAD_MAX_TIME"
                   --progress-bar --config /dev/fd/3 -o "$part")
    if [ -s "$part" ]; then
      args+=(--continue-at -)
      msg "Tentativa $tentativa/$DOWNLOAD_TENTATIVAS: retomando download parcial existente."
    else
      msg "Tentativa $tentativa/$DOWNLOAD_TENTATIVAS: baixando de $INSTALADOR_HOST/$INSTALADOR_ARQUIVO ..."
    fi
    registrar "DOWNLOAD" "curl --fail --location --proto =https --proto-redir =https --connect-timeout 30 --max-time $DOWNLOAD_MAX_TIME --config <fd> -o installer.zip.part (tentativa $tentativa; URL omitida)"
    "$CURL_CMD" "${args[@]}" </dev/null \
      3<<<"url = \"$(escapar_curl_config "$URL_INSTALADOR")\"" &
    CHILD_PID=$!
    wait "$CHILD_PID"; codigo=$?
    CHILD_PID=""
    if [ "$codigo" -eq 0 ] && [ -f "$part" ]; then
      mv "$part" "$ZIP_ARQUIVO"
      fim="$(date +%s)"
      ZIP_TAMANHO="$(tamanho_bytes "$ZIP_ARQUIVO")"
      FASE="DOWNLOAD_OK"; ULTIMA_OK="DOWNLOAD_OK"; estado_gravar
      msg "Download concluído: installer.zip com $ZIP_TAMANHO bytes em $((fim - inicio))s."
      return 0
    fi
    registrar "DOWNLOAD" "Tentativa $tentativa falhou (curl código $codigo)"
    printf '  Download falhou nesta tentativa (código %s).\n' "$codigo"
    if [ "$tentativa" -lt "$DOWNLOAD_TENTATIVAS" ]; then
      printf '  Aguardando %ss antes da próxima tentativa (Ctrl+C cancela sem impacto)...\n' "$DOWNLOAD_ATRASO"
      sleep "$DOWNLOAD_ATRASO"
    fi
    tentativa=$((tentativa + 1))
  done
  encerrar 6 "FALHA ANTES DA PARADA" "FALHA_DOWNLOAD" \
    "Download falhou após $DOWNLOAD_TENTATIVAS tentativas. O serviço NÃO foi parado. O arquivo parcial (se houver) ficou em $part para retomada."
}

# ---------------------------------------------------------------------------
# Fase C — validação do ZIP e descompactação (serviço ainda no ar)
# ---------------------------------------------------------------------------
falha_zip() { # detalhe
  encerrar 7 "FALHA ANTES DA PARADA" "FALHA_ZIP" \
    "$1 O serviço NÃO foi parado. ZIP preservado em $ZIP_ARQUIVO para investigação."
}

validar_e_extrair_zip() {
  local revalidando="${1:-0}" hash_gravado="$ZIP_SHA256"
  titulo 4 "Validação do instalador (serviço continua no ar)"
  FASE="VALIDANDO_ZIP"; estado_gravar
  [ -f "$ZIP_ARQUIVO" ] && [ ! -L "$ZIP_ARQUIVO" ] || \
    falha_zip "Arquivo installer.zip não encontrado ou é link simbólico."
  ZIP_TAMANHO="$(tamanho_bytes "$ZIP_ARQUIVO")"
  if [ "$ZIP_TAMANHO" -lt "$MIN_ZIP_BYTES" ]; then
    falha_zip "ZIP pequeno demais: $ZIP_TAMANHO bytes (mínimo plausível: $MIN_ZIP_BYTES)."
  fi
  msg "Tamanho do ZIP: $ZIP_TAMANHO bytes."
  local assinatura
  assinatura="$(head -c 4 "$ZIP_ARQUIVO" | od -An -tx1 | tr -d ' \n')"
  if [ "$assinatura" != "504b0304" ]; then
    falha_zip "Assinatura inválida (não é ZIP; pode ser página de erro disfarçada)."
  fi
  msg "Assinatura ZIP (PK) conferida."
  if ! unzip -t "$ZIP_ARQUIVO" >/dev/null 2>&1; then
    falha_zip "Teste de integridade unzip -t reprovou (ZIP corrompido/incompleto)."
  fi
  msg "Integridade (unzip -t): OK."
  ZIP_SHA256="$(sha256sum "$ZIP_ARQUIVO" | awk '{print $1}')"
  msg "SHA-256 do ZIP: $ZIP_SHA256"
  # Retomada após extração: o ZIP tem que ser o mesmo já validado. ZIP
  # trocado (ou estado sem hash) não reaproveita a validação anterior.
  if [ "$revalidando" -eq 1 ]; then
    if [ -z "$hash_gravado" ]; then
      falha_zip "Estado sem SHA-256 gravado do ZIP validado; inicie uma execução nova."
    fi
    if [ "$ZIP_SHA256" != "$hash_gravado" ]; then
      falha_zip "ZIP divergiu do SHA-256 validado anteriormente (arquivo trocado?)."
    fi
    msg "SHA-256 confere com o ZIP validado anteriormente."
  fi
  if [ -n "$CHECKSUM_ESPERADO" ] && [ "$ZIP_SHA256" != "$CHECKSUM_ESPERADO" ]; then
    falha_zip "Checksum SHA-256 divergente do informado."
  fi
  [ -n "$CHECKSUM_ESPERADO" ] && msg "Checksum confere com o informado."
  # Conteúdo seguro (anti zip-slip) e install.sh
  local entradas entrada install_encontrados=0 install_caminho=""
  entradas="$(unzip -Z1 "$ZIP_ARQUIVO" 2>/dev/null)" || falha_zip "Não foi possível listar o conteúdo do ZIP."
  while IFS= read -r entrada; do
    [ -n "$entrada" ] || continue
    case "$entrada" in
      /*|../*|*/../*|*/..|..|.)
        falha_zip "Conteúdo inseguro no ZIP (caminho absoluto ou com ../): $entrada" ;;
    esac
    case "$entrada" in
      install.sh|*/install.sh)
        install_encontrados=$((install_encontrados + 1))
        install_caminho="$entrada"
        ;;
    esac
  done <<EOF_ENTRADAS
$entradas
EOF_ENTRADAS
  # Entrada duplicada sobrescreveria a anterior na extração sem aviso.
  local duplicadas
  duplicadas="$(printf '%s\n' "$entradas" | sort | uniq -d)"
  if [ -n "$duplicadas" ]; then
    falha_zip "ZIP com entradas duplicadas (sobrescrita silenciosa): $(printf '%s' "$duplicadas" | head -n 3 | tr '\n' ' ')"
  fi
  if [ "$install_encontrados" -eq 0 ]; then
    falha_zip "install.sh não encontrado no ZIP."
  fi
  if [ "$install_encontrados" -gt 1 ]; then
    falha_zip "Mais de um install.sh no ZIP ($install_encontrados); não é seguro adivinhar qual usar."
  fi
  if [ "$install_caminho" != "install.sh" ] && [ "$revalidando" -eq 0 ]; then
    printf '  O install.sh está num subdiretório: %s\n' "$install_caminho"
    if ! perguntar_sim_nao "  Usar esse install.sh mesmo assim?"; then
      falha_zip "Operador não confirmou o install.sh em subdiretório."
    fi
  fi
  INSTALL_SH="$RUN_DIR/extraido/$install_caminho"
  # Espaço fino: descompactado + margem
  local descompactado_kb livre_kb necessario_kb
  descompactado_kb="$(unzip -l "$ZIP_ARQUIVO" 2>/dev/null | awk 'END {print int($1/1024)+1}')"
  necessario_kb=$((descompactado_kb + MARGEM_KB))
  livre_kb="$(espaco_livre_kb "$RUN_DIR")"
  if [ -n "$livre_kb" ] && [ "$livre_kb" -lt "$necessario_kb" ]; then
    falha_zip "Espaço insuficiente para descompactar: livres $livre_kb KB, necessários $necessario_kb KB (descompactado + margem)."
  fi
  msg "Espaço para descompactar conferido (necessários ~$necessario_kb KB)."
  FASE="ZIP_VALIDADO"
  [ "$(ordem_fase "$ULTIMA_OK")" -lt 3 ] && ULTIMA_OK="ZIP_VALIDADO"
  estado_gravar
  # Descompactação SEMPRE refeita do ZIP validado, em diretório novo/vazio:
  # extração anterior pode ter sido adulterada entre cancelamento e
  # retomada, então nunca é reaproveitada (é preservada ao lado).
  if [ -e "$RUN_DIR/extraido" ] || [ -L "$RUN_DIR/extraido" ]; then
    local incompleto
    incompleto="$(nome_unico "$RUN_DIR/extraido-incompleto-$(carimbo)")"
    mv "$RUN_DIR/extraido" "$incompleto" || \
      falha_zip "Não foi possível preservar a extração anterior."
    msg "Extração anterior preservada como $incompleto."
  fi
  mkdir "$RUN_DIR/extraido" || falha_zip "Não foi possível criar o diretório de extração."
  chmod 700 "$RUN_DIR/extraido"
  if ! unzip -q "$ZIP_ARQUIVO" -d "$RUN_DIR/extraido"; then
    falha_zip "Falha ao descompactar o ZIP."
  fi
  # Conteúdo extraído seguro: install.sh regular (não symlink), sem
  # arquivo especial/setuid e sem link simbólico apontando para fora da
  # extração. (O unzip não escreve através de symlink: ele erra, e o
  # erro acima já aborta antes da parada.)
  if [ -L "$INSTALL_SH" ] || [ ! -f "$INSTALL_SH" ]; then
    falha_zip "install.sh não é arquivo regular após descompactar (symlink ou ausente)."
  fi
  local especial extraido_canon link alvo resolvido
  especial="$(find "$RUN_DIR/extraido" \( -type b -o -type c -o -type p \
    -o -type s -o -perm /6000 \) -print -quit 2>/dev/null)"
  if [ -n "$especial" ]; then
    falha_zip "Conteúdo inseguro no ZIP (arquivo especial ou setuid/setgid): ${especial#"$RUN_DIR"/extraido/}"
  fi
  extraido_canon="$(readlink -f "$RUN_DIR/extraido")"
  while IFS= read -r -d '' link; do
    alvo="$(readlink "$link")"
    case "$alvo" in
      /*) resolvido="$(readlink -m "$alvo")" ;;
      *)  resolvido="$(readlink -m "$(dirname "$link")/$alvo")" ;;
    esac
    case "$resolvido" in
      "$extraido_canon"|"$extraido_canon"/*) : ;;
      *) falha_zip "Conteúdo inseguro no ZIP (link simbólico para fora da extração): ${link#"$RUN_DIR"/extraido/} -> $alvo" ;;
    esac
  done < <(find "$RUN_DIR/extraido" -type l -print0 2>/dev/null)
  # Permissões vindas do ZIP não podem deixar a extração gravável por outros.
  find "$RUN_DIR/extraido" -perm /022 -exec chmod go-w {} + 2>/dev/null || true
  chmod 700 "$RUN_DIR/extraido"
  chmod +x "$INSTALL_SH" || falha_zip "Não foi possível dar permissão de execução ao install.sh."
  [ -x "$INSTALL_SH" ] || falha_zip "install.sh não está executável: $INSTALL_SH"
  FASE="EXTRAIDO"
  [ "$(ordem_fase "$ULTIMA_OK")" -lt 4 ] && ULTIMA_OK="EXTRAIDO"
  estado_gravar
  msg "Instalador pronto e validado — serviço ainda no ar."
  msg "  Arquivo: installer.zip ($ZIP_TAMANHO bytes)  SHA-256: $ZIP_SHA256"
  msg "  install.sh: $INSTALL_SH"
}

# ---------------------------------------------------------------------------
# Tela 5 — trava do downtime; Fase D — parada confirmada; Fase E — backup
# ---------------------------------------------------------------------------
# 2ª (e última) confirmação digitada do caminho feliz. Uma única palavra
# cobre, de forma declarada na tela e registrada no log: backup do banco,
# janela aprovada, parada do serviço, backup de data/log/tmp por
# movimentação e abertura do instalador. Qualquer outra resposta (ou EOF)
# cancela mantendo o serviço como está.
trava_downtime() { # [retomada] — retomada: serviço já parado nesta execução
  local contexto="${1:-}"
  titulo 5 "Antes de parar o serviço — última trava (2ª confirmação)"
  if [ "$contexto" = "retomada" ]; then
    printf '  Retomada: o serviço já foi parado nesta execução.\n'
  else
    printf '  A partir daqui o ambiente ficará indisponível até a subida e validação.\n'
  fi
  cat <<'EOF'
  Ao digitar a palavra abaixo você declara e autoriza, em conjunto:
   a) o backup do banco de dados já foi feito e confirmado FORA deste
      executável (ele não faz backup de banco);
   b) a janela de manutenção está aprovada e os usuários foram avisados,
      conforme o processo da equipe;
   c) PARAR o WildFly agora (ou mantê-lo parado, na retomada);
   d) MOVER standalone/data, log e tmp para o backup com timestamp
      (nada é apagado; rollback é mover de volta);
   e) abrir em seguida o install.sh oficial para você responder às telas.
  Se qualquer item acima não for verdade, NÃO digite: pressione ENTER
  para cancelar sem avançar.
EOF
  if ! confirmar_palavra "PARAR-E-INSTALAR" "  Para confirmar a) a e) e seguir, digite PARAR-E-INSTALAR: "; then
    if [ "$contexto" = "retomada" ]; then
      encerrar 4 "CANCELADO PELO OPERADOR" "CANCELADO_APOS_PARADA" \
        "Confirmação PARAR-E-INSTALAR não digitada na retomada. Serviço permanece PARADO; instalador validado ficou guardado para reaproveitar com --retomar."
    fi
    encerrar 4 "CANCELADO PELO OPERADOR" "CANCELADO" \
      "Confirmação PARAR-E-INSTALAR não digitada (backup do banco/janela/parada não declarados). Serviço continua no ar; instalador validado ficou guardado para reaproveitar com --retomar."
  fi
  registrar "$FASE" "Declaração conjunta registrada: backup do banco confirmado fora do executável, janela aprovada/usuários avisados, parada, backup de data/log/tmp e instalação autorizados (PARAR-E-INSTALAR)"
}

# Executa comando capturando saída para tela + log, preservando o código real.
executar_capturando() { # rotulo comando...
  local rotulo="$1"; shift
  local captura codigo=0
  captura="$(mktemp "$RUN_DIR/.saida-comando.XXXXXX")" || return 1
  registrar "$FASE" "Executando: $rotulo"
  # 9>&- : o daemon do WildFly não pode herdar o fd do lock, senão o lock
  # fica preso nele e nenhuma atualização futura consegue rodar.
  "$@" > "$captura" 2>&1 < /dev/null 9>&- &
  CHILD_PID=$!
  wait "$CHILD_PID"; codigo=$?
  CHILD_PID=""
  if [ -s "$captura" ]; then
    sed 's/^/  | /' "$captura"
    while IFS= read -r linha; do
      registrar "$FASE" "saída: $linha"
    done < "$captura"
  fi
  registrar "$FASE" "$rotulo terminou com código $codigo"
  ULTIMA_SAIDA_ARQUIVO="$captura"
  return "$codigo"
}
ULTIMA_SAIDA_ARQUIVO=""

aguardar_processo() { # presente|ausente timeout -> 0 se atingiu o estado
  local desejado="$1" limite="$2" esperado=0
  while :; do
    if processo_no_ar; then
      [ "$desejado" = "presente" ] && return 0
    else
      [ "$desejado" = "ausente" ] && return 0
    fi
    esperado="$(awk -v e="$esperado" -v i="$INTERVALO_POLL" 'BEGIN {printf "%.3f", e+i}')"
    if awk -v e="$esperado" -v l="$limite" 'BEGIN {exit !(e>l)}'; then
      return 1
    fi
    sleep "$INTERVALO_POLL"
  done
}

parar_servico() {
  titulo 6 "Parada do serviço e backup de data/log/tmp"
  FASE="PARANDO_SERVICO"; estado_gravar
  msg "Parando o WildFly: bash $SERVICE_SCRIPT stop"
  local codigo=0
  executar_capturando "stop do WildFly" bash "$SERVICE_SCRIPT" stop || codigo=$?
  if ! aguardar_processo "ausente" "$TIMEOUT_PARADA"; then
    encerrar 8 "FALHA COM SERVIÇO PARADO" "FALHA_PARADA" \
      "O processo do WildFly continua no ar após o stop (código $codigo) e $TIMEOUT_PARADA s de espera. Nada foi movido e o instalador NÃO foi chamado. Este executável não mata processo: investigue manualmente."
  fi
  if [ "$codigo" -ne 0 ]; then
    printf '  ATENÇÃO: o stop retornou código %s, mas o processo não está mais no ar.\n' "$codigo"
    printf '  Confira a saída acima (erros conhecidos do script de serviço são registrados, não escondidos).\n'
    if ! perguntar_sim_nao "  Prosseguir mesmo assim para o backup e a instalação?"; then
      encerrar 8 "FALHA COM SERVIÇO PARADO" "FALHA_PARADA" \
        "Stop retornou código $codigo e o operador não autorizou prosseguir. Serviço está parado, nada foi movido/instalado. Decida a subida manualmente ou retome depois."
    fi
    registrar "PARADA" "Operador autorizou prosseguir apesar do stop com código $codigo"
  fi
  FASE="SERVICO_PARADO"; ULTIMA_OK="SERVICO_PARADO"; estado_gravar
  msg "Parada confirmada: processo do WildFly não está mais no ar. Começou o downtime."
}

manifesto_registrar() { # texto
  printf '%s\n' "$1" >> "$BACKUP_DIR/manifesto.txt"
  registrar "BACKUP" "$1"
}

backup_standalone() {
  if [ -n "$BACKUP_DIR" ] && [ "$ORD_INICIAL" -ge 6 ] && \
     [ -f "$BACKUP_DIR/manifesto.txt" ] && [ ! -L "$BACKUP_DIR" ]; then
    msg "Backup já realizado nesta execução: $BACKUP_DIR"
    return 0
  fi
  FASE="BACKUP"; estado_gravar
  if [ -n "$BACKUP_DIR" ]; then
    # Interrupção no meio da movimentação: completa o MESMO backup, para o
    # manifesto continuar sendo a fonte única do rollback. Backup
    # registrado sem manifesto íntegro é falha fechada, nunca um novo órfão.
    if [ -L "$BACKUP_DIR" ] || [ ! -f "$BACKUP_DIR/manifesto.txt" ] || \
       [ -L "$BACKUP_DIR/manifesto.txt" ]; then
      encerrar 9 "FALHA COM SERVIÇO PARADO" "FALHA_BACKUP" \
        "Backup registrado em $BACKUP_DIR sem manifesto íntegro. Serviço parado, nada instalado; confira manualmente onde está cada diretório."
    fi
    msg "Retomando backup parcial existente: $BACKUP_DIR (completando movimentações)"
    manifesto_registrar "retomada do backup parcial em $(agora_iso)"
  else
    BACKUP_DIR="$(nome_unico "$RUN_DIR/backup-standalone-$(carimbo)")"
    if ! mkdir "$BACKUP_DIR"; then
      encerrar 9 "FALHA COM SERVIÇO PARADO" "FALHA_BACKUP" \
        "Não foi possível criar o diretório de backup $BACKUP_DIR. Serviço parado, nada instalado."
    fi
    chmod 700 "$BACKUP_DIR"
    {
      printf 'Backup de standalone/data, log e tmp (movimentação, nada apagado)\n'
      printf 'execucao=%s\n' "$RUN_ID"
      printf 'criado_em=%s\n' "$(agora_iso)"
      printf 'origem_base=%s\n' "$STANDALONE_DIR"
      printf 'destino_base=%s\n' "$BACKUP_DIR"
    } > "$BACKUP_DIR/manifesto.txt"
    chmod 600 "$BACKUP_DIR/manifesto.txt"
  fi
  estado_gravar
  local item origem destino tamanho
  local -a movidos=()
  for item in data log tmp; do
    origem="$STANDALONE_DIR/$item"
    destino="$BACKUP_DIR/$item"
    if [ ! -e "$origem" ] && [ ! -L "$origem" ]; then
      if [ -e "$destino" ] || [ -L "$destino" ]; then
        manifesto_registrar "$item: já estava no backup (movimentação anterior); nada a mover"
        msg "standalone/$item já estava no backup; registrado no manifesto."
      else
        manifesto_registrar "$item: não existia na origem; nada a mover"
        msg "standalone/$item não existia; registrado no manifesto."
      fi
      continue
    fi
    if [ -e "$destino" ] || [ -L "$destino" ]; then
      # Origem e destino ocupados: mover aninharia um dentro do outro.
      manifesto_registrar "$item: CONFLITO origem e destino ocupados ($origem e $destino); nada movido"
      encerrar 9 "FALHA COM SERVIÇO PARADO" "FALHA_BACKUP" \
        "standalone/$item existe na origem e no backup ao mesmo tempo. Serviço parado, nada instalado; confira o manifesto $BACKUP_DIR/manifesto.txt e decida manualmente."
    fi
    if [ -L "$origem" ]; then
      manifesto_registrar "$item: origem é link simbólico; movido o link, alvo não tocado"
    fi
    tamanho="$(du -sh "$origem" 2>/dev/null | awk '{print $1}')"
    msg "Movendo standalone/$item ($tamanho) para o backup..."
    if "$MV_CMD" "$origem" "$destino"; then
      movidos+=("$item")
      manifesto_registrar "$item: movido de $origem para $destino (tamanho $tamanho) em $(agora_iso)"
    else
      manifesto_registrar "$item: FALHA ao mover de $origem para $destino em $(agora_iso)"
      printf '  ERRO ao mover standalone/%s. Tentando desfazer as movimentações já feitas...\n' "$item"
      local desfeito=1 i
      for (( i=${#movidos[@]}-1; i>=0; i-- )); do
        if "$MV_CMD" "$BACKUP_DIR/${movidos[$i]}" "$STANDALONE_DIR/${movidos[$i]}"; then
          manifesto_registrar "${movidos[$i]}: movimentação desfeita (voltou para a origem)"
        else
          manifesto_registrar "${movidos[$i]}: FALHA ao desfazer movimentação"
          desfeito=0
        fi
      done
      if [ "$desfeito" -eq 0 ]; then
        encerrar 13 "FALHA COM SERVIÇO PARADO" "FALHA_ROLLBACK" \
          "Backup falhou e o rollback das movimentações também falhou. Confira onde cada diretório está pelo manifesto: $BACKUP_DIR/manifesto.txt"
      fi
      if [ "$SERVICO_INICIAL" = "rodando" ] && perguntar_sim_nao "  Tentar subir o serviço de volta agora?"; then
        if subir_servico_simples; then
          encerrar 9 "FALHA COM SERVIÇO PARADO" "FALHA_BACKUP" \
            "Backup de data/log/tmp falhou; movimentações desfeitas e serviço subido de volta. Nada foi instalado."
        fi
      fi
      encerrar 9 "FALHA COM SERVIÇO PARADO" "FALHA_BACKUP" \
        "Backup de data/log/tmp falhou; movimentações desfeitas. Serviço permanece parado e nada foi instalado."
    fi
  done
  FASE="BACKUP_OK"; ULTIMA_OK="BACKUP_OK"; estado_gravar
  msg "Backup concluído por movimentação (nada foi apagado): $BACKUP_DIR"
  msg "Manifesto: $BACKUP_DIR/manifesto.txt"
}

# Restaura data/log/tmp do backup. Retorna 0 ok, 1 falha, 2 já restaurado.
restaurar_backup() {
  if [ -z "$BACKUP_DIR" ] || [ ! -f "$BACKUP_DIR/manifesto.txt" ]; then
    printf '  Nenhum backup registrado nesta execução.\n'
    return 1
  fi
  local item existe_no_backup=0
  for item in data log tmp; do
    [ -e "$BACKUP_DIR/$item" ] && existe_no_backup=1
  done
  if [ "$existe_no_backup" -eq 0 ]; then
    printf '  Backup já restaurado anteriormente (manifesto confere); nada a mover de novo.\n'
    registrar "ROLLBACK" "Restauração solicitada, mas backup já estava restaurado; nada movido"
    return 2
  fi
  printf '  Restaurando data/log/tmp do backup (isto NÃO desfaz aplicação nem banco)...\n'
  mkdir -p "$STANDALONE_DIR" 2>/dev/null || true
  local falhas=0 pos_falha=""
  for item in tmp log data; do
    [ -e "$BACKUP_DIR/$item" ] || continue
    if [ -e "$STANDALONE_DIR/$item" ] || [ -L "$STANDALONE_DIR/$item" ]; then
      if [ -z "$pos_falha" ]; then
        pos_falha="$(nome_unico "$RUN_DIR/pos-falha-$(carimbo)")"
        mkdir "$pos_falha" && chmod 700 "$pos_falha"
      fi
      printf '  standalone/%s novo existe; preservando em %s antes de restaurar.\n' "$item" "$pos_falha/$item"
      if ! "$MV_CMD" "$STANDALONE_DIR/$item" "$pos_falha/$item"; then
        printf '  ERRO ao preservar standalone/%s novo.\n' "$item"
        falhas=$((falhas + 1))
        continue
      fi
      manifesto_registrar "$item: diretório novo preservado em $pos_falha/$item antes da restauração"
    fi
    if "$MV_CMD" "$BACKUP_DIR/$item" "$STANDALONE_DIR/$item"; then
      manifesto_registrar "$item: restaurado para $STANDALONE_DIR/$item em $(agora_iso)"
      printf '  standalone/%s restaurado.\n' "$item"
    else
      manifesto_registrar "$item: FALHA ao restaurar para $STANDALONE_DIR/$item"
      printf '  ERRO ao restaurar standalone/%s.\n' "$item"
      falhas=$((falhas + 1))
    fi
  done
  if [ "$falhas" -gt 0 ]; then
    return 1
  fi
  manifesto_registrar "restaurado_em=$(agora_iso)"
  return 0
}

# Subida simples (rollback/contingência): start + processo presente.
subir_servico_simples() {
  local codigo=0
  msg "Subindo o WildFly: bash $SERVICE_SCRIPT start"
  executar_capturando "start do WildFly" bash "$SERVICE_SCRIPT" start || codigo=$?
  if grep -qiE 'warning|started with errors' "$ULTIMA_SAIDA_ARQUIVO" 2>/dev/null; then
    ALERTA_START="sim"
    printf '  ALERTA: a saída do start contém WARNING/started with errors.\n'
  fi
  if [ "$codigo" -ne 0 ]; then
    # Processo presente não apaga o erro do start: vira alerta, não sucesso.
    ALERTA_START="sim"
    printf '  ALERTA: o start retornou código %s.\n' "$codigo"
    registrar "SUBIDA" "Start retornou código $codigo (alerta registrado)"
  fi
  if aguardar_processo "presente" "$TIMEOUT_SUBIDA"; then
    msg "Processo do WildFly detectado no ar (start código $codigo)."
    return 0
  fi
  printf '  Processo do WildFly não apareceu em %s s (start código %s).\n' "$TIMEOUT_SUBIDA" "$codigo"
  return 1
}

# ---------------------------------------------------------------------------
# Telas 7–9 — instalador manual guiado e conferência pós-instalador
# ---------------------------------------------------------------------------
cartao_respostas() {
  titulo 7 "Instalador oficial — você responde às telas dele"
  cat <<EOF
  O instalador oficial vai abrir. VOCÊ responde às telas dele; este
  executável não digita nada por você. Roteiro esperado (confira cada
  tela; se algo diferir do roteiro, pare e avalie antes de continuar):
   1. Select your language ............ digite 0   (bra)
   2. Bem-vindo ....................... digite 1   (continuar)
   3. Destino da aplicação ............ digite $APP_DIR/
   4. Continuar ....................... digite 1
   5. Editando a instalação existente . digite 1   (Atualizar instância)
        ATENÇÃO: NÃO é o padrão (0 = Adicionar) e NUNCA digite 2 (Remover).
   6. Nome da instância ............... $INSTANCIA
   7. Continuar ....................... digite 1
   8. Versão atual .................... ENTER para a versão detectada,
        ou a versão específica — decisão sua, conforme o estado real.
   9. Continuar (atualiza aplicação) .. digite 1
  10. ENTER para atualizar o banco ..... só prossiga com o backup confirmado
  11. Tela "Backup da base de dados" .. digite 1
  12. Aguarde "Installation was successful" e confira o caminho exibido.
EOF
}

# Menu de contingência após falha do instalador.
# Retorna: 0 = repetir instalador; demais casos encerram aqui.
menu_contingencia_instalador() {
  printf '\n============================================================\n'
  printf ' ATENÇÃO: o instalador terminou com erro (código %s). O serviço está PARADO.\n' "${INSTALL_CODIGO:-?}"
  printf ' A aplicação/banco podem estar parcialmente atualizados.\n'
  printf ' Este executável NÃO desfaz instalação nem scripts de banco.\n'
  printf ' Opções:\n'
  printf '  [1] Manter parado e encerrar para investigação/suporte  (padrão)\n'
  printf '  [2] Abrir o instalador novamente (guiado)\n'
  printf '  [3] Restaurar data/log/tmp do backup e tentar subir a versão anterior\n'
  printf '      (exige digitar RESTAURAR; não desfaz aplicação/banco)\n'
  printf '============================================================\n'
  local escolha=""
  ler_resposta "Escolha [1]: " escolha || escolha="1"
  case "$escolha" in
    2)
      registrar "CONTINGENCIA" "Operador escolheu repetir o instalador guiado"
      return 0
      ;;
    3)
      if ! confirmar_palavra "RESTAURAR" "  Para restaurar data/log/tmp e tentar subir, digite RESTAURAR: "; then
        encerrar 10 "FALHA COM SERVIÇO PARADO" "FALHA_INSTALADOR" \
          "Instalador falhou (código ${INSTALL_CODIGO:-?}) e a restauração não foi confirmada. Serviço permanece parado para investigação."
      fi
      local rc=0
      restaurar_backup || rc=$?
      if [ "$rc" -eq 1 ]; then
        encerrar 13 "FALHA COM SERVIÇO PARADO" "FALHA_ROLLBACK" \
          "Restauração de data/log/tmp falhou. Confira o manifesto: $BACKUP_DIR/manifesto.txt"
      fi
      if subir_servico_simples; then
        encerrar 10 "FALHA COM SERVIÇO PARADO" "FALHA_INSTALADOR" \
          "Instalador falhou (código ${INSTALL_CODIGO:-?}); data/log/tmp restaurados e serviço subido de volta. Aplicação/banco podem estar parcialmente atualizados — valide antes de liberar o ambiente."
      fi
      encerrar 11 "FALHA COM SERVIÇO PARADO" "FALHA_SUBIDA" \
        "Instalador falhou e, após restaurar data/log/tmp, o serviço não subiu. Ambiente parado; investigue o log do servidor."
      ;;
    *)
      encerrar 10 "FALHA COM SERVIÇO PARADO" "FALHA_INSTALADOR" \
        "Instalador falhou (código ${INSTALL_CODIGO:-?}). Serviço mantido parado para investigação/suporte, sem subida automática."
      ;;
  esac
}

executar_instalador() {
  while :; do
    cartao_respostas
    # Sem nova palavra digitada: a autorização de instalar já foi dada na
    # 2ª confirmação (PARAR-E-INSTALAR). Aqui é só uma pausa para ler o
    # cartão acima; EOF/Ctrl+C cancela com o serviço parado e registrado.
    local pausa=""
    if ! ler_resposta "  Leia o cartão acima. Pressione ENTER para abrir o instalador (Ctrl+C cancela): " pausa; then
      printf '\n*** ATENÇÃO: serviço PARADO e backup de data/log/tmp já movido. ***\n'
      encerrar 4 "CANCELADO PELO OPERADOR" "CANCELADO_APOS_PARADA" \
        "Instalador não aberto (EOF na pausa do cartão de respostas). Serviço permanece PARADO; retome com --retomar $RUN_ID --executar ou restaure manualmente pelo manifesto $BACKUP_DIR/manifesto.txt."
    fi
    registrar "$FASE" "Cartão de respostas exibido e ENTER pressionado para abrir o instalador"
    titulo 8 "Instalador oficial em execução (manual)"
    FASE="INSTALADOR_EM_EXECUCAO"; estado_gravar
    registrar "INSTALADOR" "Início do install.sh manual em $(agora_iso)"
    local inicio fim codigo=0 diretorio_install
    inicio="$(date +%s)"
    diretorio_install="$(dirname "$INSTALL_SH")"
    ( cd "$diretorio_install" && exec "./$(basename "$INSTALL_SH")" ) <&0 &
    CHILD_PID=$!
    wait "$CHILD_PID"; codigo=$?
    CHILD_PID=""
    fim="$(date +%s)"
    INSTALL_CODIGO="$codigo"
    registrar "INSTALADOR" "Fim do install.sh: código $codigo, duração $((fim - inicio))s (respostas do operador não são registradas)"
    if [ "$codigo" -eq 0 ]; then
      FASE="INSTALADOR_OK"; ULTIMA_OK="INSTALADOR_OK"; estado_gravar
      msg "Instalador encerrado com código 0 em $((fim - inicio))s."
      return 0
    fi
    FASE="FALHA_INSTALADOR"; estado_gravar
    menu_contingencia_instalador
    # menu só retorna se o operador escolheu repetir o instalador
  done
}

conferencia_pos_instalador() {
  titulo 9 "Conferência pós-instalador (antes de subir)"
  # Pergunta única combinada (antes eram duas): sucesso na tela final E
  # caminho exibido conferindo com o esperado. ENTER = não (padrão seguro).
  if ! perguntar_sim_nao "  A tela final mostrou \"Installation was successful\" E o caminho exibido confere com $APP_DIR ?"; then
    ALERTAS_FINAL+=("operador não confirmou, em conjunto, 'Installation was successful' e o caminho da tela final ($APP_DIR)")
    registrar "POS_INSTALADOR" "Operador NÃO confirmou em conjunto Installation was successful + caminho da tela final"
    printf '  Divergência registrada. O padrão seguro é NÃO subir e investigar.\n'
    if ! perguntar_sim_nao "  Subir o serviço mesmo assim, ciente da divergência?"; then
      encerrar 12 "FALHA COM SERVIÇO PARADO" "FALHA_VALIDACAO_POS_INSTALADOR" \
        "Conferência pós-instalador não aprovada pelo operador. Serviço permanece parado para investigação (confira o caminho/versão instalados antes de subir)."
    fi
    registrar "POS_INSTALADOR" "Operador autorizou subir apesar da divergência"
  else
    registrar "POS_INSTALADOR" "Operador confirmou Installation was successful e o caminho da tela final"
  fi
}

# ---------------------------------------------------------------------------
# Tela 10/11 — subida e validação em camadas (sem sucesso falso)
# ---------------------------------------------------------------------------
validar_url() {
  # Retorna 0 se respondeu (2xx/3xx/401/403), 1 caso contrário.
  local tentativas_max tentativa=1 codigo_http saida
  tentativas_max="$(awk -v t="$TIMEOUT_URL" -v i="$INTERVALO_URL" \
    'BEGIN { if (i<=0) i=1; n=int(t/i); if (n<1) n=1; print n }')"
  while [ "$tentativa" -le "$tentativas_max" ]; do
    # URL por --config em fd (fora do argv/ps); redirect só http/https.
    saida="$("$CURL_CMD" --silent --show-error --max-time 10 \
      --proto '=http,https' --proto-redir '=http,https' \
      --config /dev/fd/3 -o /dev/null -w '%{http_code}' 2>/dev/null \
      3<<<"url = \"$(escapar_curl_config "$URL_VALIDACAO")\"")"
    codigo_http="$saida"
    case "$codigo_http" in
      2??|3??|401|403)
        msg "URL de validação respondeu HTTP $codigo_http (host $URL_VALIDACAO_HOST)."
        registrar "VALIDACAO" "URL respondeu HTTP $codigo_http (host $URL_VALIDACAO_HOST)"
        return 0
        ;;
    esac
    registrar "VALIDACAO" "URL ainda não validada: HTTP ${codigo_http:-sem resposta} (tentativa $tentativa/$tentativas_max, host $URL_VALIDACAO_HOST)"
    if [ "$tentativa" -lt "$tentativas_max" ]; then
      sleep "$INTERVALO_URL"
    fi
    tentativa=$((tentativa + 1))
  done
  printf '  URL de validação NÃO respondeu como esperado (último HTTP: %s).\n' "${codigo_http:-sem resposta}"
  return 1
}

subir_e_validar() {
  titulo 10 "Subida e validação (sem sucesso falso)"
  # Camada 1+2: start e processo (com menu de contingência se falhar)
  while :; do
    FASE="INICIANDO_SERVICO"; estado_gravar
    ALERTA_START="nao"
    if subir_servico_simples; then
      break
    fi
    printf '\n============================================================\n'
    printf ' ATENÇÃO: o serviço não subiu. O ambiente está PARADO.\n'
    printf ' Opções:\n'
    printf '  [1] Manter parado e encerrar para investigação  (padrão)\n'
    printf '  [2] Tentar subir novamente (após olhar o log do servidor)\n'
    printf '  [3] Restaurar data/log/tmp do backup e tentar subir\n'
    printf '      (exige digitar RESTAURAR; não desfaz aplicação/banco)\n'
    printf '============================================================\n'
    local escolha=""
    ler_resposta "Escolha [1]: " escolha || escolha="1"
    case "$escolha" in
      2) registrar "CONTINGENCIA" "Operador escolheu tentar subir novamente" ;;
      3)
        if ! confirmar_palavra "RESTAURAR" "  Para restaurar data/log/tmp e tentar subir, digite RESTAURAR: "; then
          encerrar 11 "FALHA COM SERVIÇO PARADO" "FALHA_SUBIDA" \
            "Serviço não subiu e a restauração não foi confirmada. Ambiente parado para investigação."
        fi
        local rc=0
        restaurar_backup || rc=$?
        if [ "$rc" -eq 1 ]; then
          encerrar 13 "FALHA COM SERVIÇO PARADO" "FALHA_ROLLBACK" \
            "Restauração de data/log/tmp falhou. Confira o manifesto: $BACKUP_DIR/manifesto.txt"
        fi
        ;;
      *)
        encerrar 11 "FALHA COM SERVIÇO PARADO" "FALHA_SUBIDA" \
          "Serviço não subiu após a instalação. Ambiente mantido parado para investigação; confira o log do servidor em $STANDALONE_DIR/log."
        ;;
    esac
  done
  FASE="SERVICO_INICIADO"; ULTIMA_OK="SERVICO_INICIADO"; estado_gravar
  if [ "$ALERTA_START" = "sim" ]; then
    ALERTAS_FINAL+=("saída do start contém WARNING/started with errors")
  fi
  # Processo permanece?
  sleep "$TEMPO_ESTABILIDADE"
  if ! processo_no_ar; then
    encerrar 12 "FALHA COM SERVIÇO PARADO" "FALHA_VALIDACAO" \
      "O processo subiu e morreu em seguida. Ambiente parado; confira o log do servidor em $STANDALONE_DIR/log."
  fi
  msg "Processo do WildFly permanece no ar."
  # Camada 3: log novo do servidor
  local server_log="$STANDALONE_DIR/log/server.log"
  if [ -f "$server_log" ]; then
    local achados
    achados="$(tail -n 500 "$server_log" 2>/dev/null | grep -iE 'ERROR|FATAL|failed|started with errors' | head -n 20 || true)"
    if [ -n "$achados" ]; then
      printf '  ALERTA: trechos de erro no log novo do servidor:\n'
      printf '%s\n' "$achados" | sed 's/^/    /'
      ALERTAS_FINAL+=("erros encontrados no log novo do servidor (server.log)")
      # Só a quantidade vai para a auditoria: o conteúdo do server.log
      # pode conter dado sensível e não é copiado para outro arquivo.
      registrar "VALIDACAO" "Erros no server.log novo: $(printf '%s\n' "$achados" | wc -l) trecho(s) exibidos ao operador (conteúdo não copiado para a auditoria)"
    else
      msg "Log novo do servidor sem ERROR/FATAL/failed nas últimas 500 linhas."
    fi
  else
    printf '  ALERTA: nenhum server.log novo em %s/log.\n' "$STANDALONE_DIR"
    ALERTAS_FINAL+=("server.log novo não encontrado após a subida")
  fi
  # Camada 4: URL (se informada)
  local url_ok="nao-informada"
  if [ "$URL_VALIDACAO_INFORMADA" = "sim" ]; then
    if [ -n "$URL_VALIDACAO" ]; then
      if validar_url; then
        url_ok="sim"
      else
        url_ok="nao"
        ALERTAS_FINAL+=("URL de validação não respondeu como esperado")
      fi
    else
      url_ok="nao"
      ALERTAS_FINAL+=("URL de validação não foi reinformada na retomada")
    fi
  fi
  FASE="VALIDADO"; ULTIMA_OK="VALIDADO"; estado_gravar
  titulo 11 "Resultado final e próximos passos"
  if [ "${#ALERTAS_FINAL[@]}" -gt 0 ]; then
    local a
    printf '  Alertas desta atualização:\n'
    for a in "${ALERTAS_FINAL[@]}"; do printf '    - %s\n' "$a"; done
    FASE="CONCLUIDO_COM_ALERTAS"; ULTIMA_OK="VALIDADO"
    encerrar 20 "CONCLUÍDO COM ALERTAS" "CONCLUIDO_COM_ALERTAS" \
      "Serviço subiu, mas há alertas acima. Valide manualmente a URL/versão antes de liberar o ambiente. Backup e log preservados em $RUN_DIR."
  fi
  if [ "$url_ok" = "nao-informada" ]; then
    FASE="CONCLUIDO_SEM_VALIDACAO_URL"; ULTIMA_OK="VALIDADO"
    encerrar 20 "CONCLUÍDO SEM VALIDAÇÃO DE URL" "CONCLUIDO_SEM_VALIDACAO_URL" \
      "Serviço subiu e passou nas checagens técnicas, mas nenhuma URL foi informada: validação manual na URL ainda pendente. Backup e log preservados em $RUN_DIR."
  fi
  FASE="CONCLUIDO"; ULTIMA_OK="CONCLUIDO"
  encerrar 0 "CONCLUÍDO E VALIDADO" "CONCLUIDO" \
    "Instalador confirmado, processo no ar, log sem erro grave e URL respondendo. Ainda assim, confira a versão na tela do ambiente. Backup e log preservados em $RUN_DIR."
}

# ---------------------------------------------------------------------------
# Retomada: ordem das fases e validações do estado gravado
# ---------------------------------------------------------------------------
ordem_fase() { # fase concluída -> número
  case "$1" in
    PREVOO_OK) printf '1' ;;
    DOWNLOAD_OK) printf '2' ;;
    ZIP_VALIDADO) printf '3' ;;
    EXTRAIDO) printf '4' ;;
    SERVICO_PARADO) printf '5' ;;
    BACKUP_OK) printf '6' ;;
    INSTALADOR_OK) printf '7' ;;
    SERVICO_INICIADO) printf '8' ;;
    VALIDADO) printf '9' ;;
    CONCLUIDO) printf '10' ;;
    *) printf '0' ;;
  esac
}

fluxo_principal() {
  # ORD_INICIAL: 0 = execução nova; >0 = retomada pulando o já concluído
  # (artefatos reaproveitados são sempre reconferidos).
  if [ "$ORD_INICIAL" -lt 2 ]; then
    baixar_instalador
    validar_e_extrair_zip 0
  elif [ "$ORD_INICIAL" -lt 4 ]; then
    validar_e_extrair_zip 0
  else
    validar_e_extrair_zip 1
  fi
  # Retomada após a parada/backup: se o serviço foi religado manualmente
  # (ou o estado não reflete a realidade), nunca mover/instalar com ele
  # no ar. Falha fechada; o operador decide parar e retomar, ou começar
  # uma execução nova.
  if [ "$ORD_INICIAL" -ge 5 ] && [ "$ORD_INICIAL" -lt 7 ] && processo_no_ar; then
    encerrar 8 "FALHA COM SERVIÇO PARADO" "FALHA_PARADA" \
      "O serviço está NO AR, mas esta execução já passou da parada/backup. Não vou mover data/log/tmp nem abrir o instalador com o serviço no ar. Confira o ambiente: pare o serviço manualmente e retome, ou inicie uma execução nova."
  fi
  if [ "$ORD_INICIAL" -lt 5 ]; then
    trava_downtime
    parar_servico
  elif [ "$ORD_INICIAL" -lt 7 ]; then
    # Retomada após a parada/backup: as circunstâncias podem ter mudado,
    # então a declaração conjunta é pedida de novo (é a 2ª confirmação
    # desta rodada; a 1ª foi RETOMAR).
    trava_downtime retomada
    titulo 6 "Retomada com serviço já parado"
    msg "Serviço já estava parado nesta execução; seguindo para o backup/instalação."
  fi
  if [ "$ORD_INICIAL" -lt 6 ]; then
    backup_standalone
  fi
  if [ "$ORD_INICIAL" -lt 7 ]; then
    executar_instalador
    conferencia_pos_instalador
  elif [ "$ORD_INICIAL" -eq 7 ]; then
    conferencia_pos_instalador
  fi
  subir_e_validar
}

fluxo_novo() {
  abertura
  preparar_entradas
  local rc=0
  prevoo || rc=$?
  if [ "$rc" -eq 5 ]; then
    printf 'Encerrando sem alterar nada (outra execução em andamento).\n'
    exit 5
  fi
  if [ "$rc" -ne 0 ]; then
    encerrar 3 "FALHA ANTES DA PARADA" "FALHA_PREVOO" \
      "Pré-voo reprovou. Nada foi alterado; corrija os itens acima e tente de novo."
  fi
  resumo_e_plano
  if [ "$MODO" != "executar" ]; then
    titulo 11 "Simulação concluída"
    printf ' SIMULAÇÃO CONCLUÍDA: nada foi criado, baixado, parado ou movido.\n'
    printf ' Para executar de verdade: %s --executar <link-do-instalador>\n' "$0"
    exit 0
  fi
  printf '\n  Para autorizar a PREPARAÇÃO (download e validação, serviço no ar),\n'
  if ! confirmar_palavra "ATUALIZAR" "  digite ATUALIZAR (qualquer outra coisa cancela sem alterar o ambiente): "; then
    encerrar 4 "CANCELADO PELO OPERADOR" "CANCELADO" \
      "Confirmação ATUALIZAR não digitada. Nada foi criado nem alterado."
  fi
  preparar_execucao_nova
  ORD_INICIAL=0
  fluxo_principal
}

fluxo_retomar() {
  RETOMANDO=1
  case "$RETOMAR_ID" in
    atualizacao-[A-Za-z0-9_-]*) : ;;
    *) erro_uso "run-id inválido para --retomar: '$RETOMAR_ID'" ;;
  esac
  RUN_ID="$RETOMAR_ID"
  RUN_DIR="$BASE_DIR/$RUN_ID"
  if [ -L "$RUN_DIR" ] || [ ! -d "$RUN_DIR" ] || [ ! -f "$RUN_DIR/estado.txt" ]; then
    printf 'ERRO: execução não encontrada: %s\n' "$RUN_DIR" >&2
    printf 'Confira os diretórios atualizacao-* em %s.\n' "$BASE_DIR" >&2
    exit 3
  fi
  # Artefatos da execução não podem ser symlink plantado (log/ZIP/.part
  # seriam seguidos e truncariam o alvo).
  local artefato
  for artefato in estado.txt auditoria.log resultado.txt installer.zip installer.zip.part; do
    if [ -L "$RUN_DIR/$artefato" ]; then
      printf 'ERRO: artefato da execução é link simbólico; não vou retomar: %s\n' \
        "$RUN_DIR/$artefato" >&2
      exit 3
    fi
  done
  if ! estado_ler "$RUN_DIR/estado.txt"; then
    printf 'ERRO: estado ilegível em %s/estado.txt\n' "$RUN_DIR" >&2
    exit 3
  fi
  # Valida o estado gravado antes de confiar nele
  if [ "$RUN_ID" != "$RETOMAR_ID" ] || ! app_formato_valido "$APP_DIR" || \
     ! instancia_valida "$INSTANCIA"; then
    printf 'ERRO: estado gravado inconsistente (run-id/aplicação/instância). Não vou retomar.\n' >&2
    exit 3
  fi
  case "$BACKUP_DIR" in
    ''|"$RUN_DIR"/*) : ;;
    *) printf 'ERRO: backup_dir fora do diretório da execução. Não vou retomar.\n' >&2; exit 3 ;;
  esac
  if [ -n "$BACKUP_DIR" ] && [ -L "$BACKUP_DIR" ]; then
    printf 'ERRO: backup_dir é link simbólico. Não vou retomar.\n' >&2
    exit 3
  fi
  ROTULO="${ROTULO:0:120}"
  derivar_caminhos
  abertura
  titulo 1 "Retomada de execução interrompida"
  printf '  Execução.............: %s\n' "$RUN_ID"
  printf '  Fase registrada......: %s\n' "$FASE"
  printf '  Última fase concluída: %s\n' "${ULTIMA_OK:-nenhuma}"
  printf '  Aplicação............: %s (instância %s)\n' "$APP_DIR" "$INSTANCIA"
  printf '  Instalador...........: %s / %s (versão detectada: %s)\n' \
    "${INSTALADOR_HOST:-?}" "${INSTALADOR_ARQUIVO:-?}" "${VERSAO_DETECTADA:-não detectada}"
  printf '  Serviço agora........: %s\n' "$(estado_servico_texto)"
  # Flags de entrada que não se aplicam à retomada (valores já gravados no
  # estado) são avisadas antes da confirmação, nunca aplicadas em silêncio.
  if [ -n "$CHECKSUM_FLAG" ] || [ -n "$APP_DIR_FLAG" ] || [ -n "$INSTANCIA_FLAG" ] || [ -n "$ROTULO_FLAG" ]; then
    printf '  Aviso: --sha256/--app/--instancia/--chamado são ignorados na retomada\n'
    printf '         (valem os valores gravados da execução).\n'
  fi
  case "$FASE" in
    CONCLUIDO|CONCLUIDO_COM_ALERTAS|CONCLUIDO_SEM_VALIDACAO_URL)
      printf '\nEsta execução já foi concluída (%s). Nova atualização = nova execução.\n' "$FASE"
      [ -f "$RUN_DIR/resultado.txt" ] && sed 's/^/  /' "$RUN_DIR/resultado.txt"
      exit 4
      ;;
    VALIDADO)
      printf '\nEsta execução já foi validada. Veja %s/resultado.txt\n' "$RUN_DIR"
      exit 0
      ;;
  esac
  local rc=0
  prevoo || rc=$?
  if [ "$rc" -eq 5 ]; then
    printf 'Encerrando sem alterar nada (outra execução em andamento).\n'
    exit 5
  fi
  if [ "$rc" -ne 0 ]; then
    encerrar 3 "FALHA ANTES DA PARADA" "FALHA_PREVOO" \
      "Pré-voo da retomada reprovou. Nada foi alterado nesta retomada."
  fi
  resumo_e_plano
  if [ "$MODO" != "executar" ]; then
    printf '\n SIMULAÇÃO DE RETOMADA: nada foi alterado.\n'
    printf ' Para retomar de verdade: %s --retomar %s --executar\n' "$0" "$RUN_ID"
    printf ' As travas da fase em que parou serão repetidas.\n'
    exit 0
  fi
  if ! confirmar_palavra "RETOMAR" "  Para retomar esta execução, digite RETOMAR: "; then
    printf 'Retomada cancelada. Nada foi alterado.\n'
    exit 4
  fi
  preparar_retomada
  ORD_INICIAL="$(ordem_fase "$ULTIMA_OK")"
  # URL do instalador só é necessária se ainda falta baixar; ela não fica
  # gravada (redação). Se veio por argumento, é conferida pelo hash sem
  # perguntar; senão, é pedida de novo e conferida pelo hash.
  if [ "$ORD_INICIAL" -lt 2 ]; then
    if [ "$URL_VIA_ARG" -eq 1 ]; then
      if ! url_instalador_valida "$URL_INSTALADOR"; then
        erro_uso "URL inválida: o link do instalador precisa começar com https:// e não conter espaços"
      fi
      if [ -n "$URL_HASH" ] && [ "$(hash_texto "$URL_INSTALADOR")" != "$URL_HASH" ]; then
        encerrar 4 "CANCELADO PELO OPERADOR" "CANCELADO" \
          "O link informado é diferente do link da execução retomada. Nada foi alterado nesta retomada; use o mesmo link ou inicie uma execução nova."
      fi
      definir_url_instalador
      msg "Link do instalador recebido por argumento e conferido com a execução retomada."
    else
      printf 'A URL completa não fica gravada; cole novamente a mesma URL do instalador\n'
      printf '(ou cancele e retome passando o link como argumento).\n'
      perguntar_url_instalador "$URL_HASH"
    fi
  elif [ "$URL_VIA_ARG" -eq 1 ]; then
    msg "Link informado ignorado nesta retomada: o instalador já foi baixado/validado."
    URL_INSTALADOR=""
  fi
  # URL de validação: só volta se passada por --validar-url (sem pergunta).
  # Sem a flag, segue sem validação de URL e o desfecho registra isso —
  # o resumo acima já mostrou esse estado antes da confirmação RETOMAR.
  if [ "$VALIDACAO_VIA_FLAG" -eq 1 ]; then
    case "$URL_VALIDACAO" in
      http://*|https://*) : ;;
      *) erro_uso "URL de validação inválida para --validar-url: precisa começar com http:// ou https://" ;;
    esac
    case "$URL_VALIDACAO" in
      *[[:space:]]*) erro_uso "URL de validação inválida para --validar-url: contém espaço" ;;
    esac
    URL_VALIDACAO_INFORMADA="sim"
    URL_VALIDACAO_HOST="$(extrair_host "$URL_VALIDACAO")"
    msg "URL de validação recebida por --validar-url (host $URL_VALIDACAO_HOST)."
  elif [ "$URL_VALIDACAO_INFORMADA" = "sim" ] && [ "$ORD_INICIAL" -lt 8 ]; then
    URL_VALIDACAO=""
    URL_VALIDACAO_HOST=""
    msg "URL de validação não reinformada (use --validar-url para validar); seguindo sem validação de URL, com registro no desfecho."
  fi
  # Instalador interrompido/falho nunca é reexecutado sozinho.
  if [ "$FASE" = "INSTALADOR_EM_EXECUCAO" ] || [ "$FASE" = "FALHA_INSTALADOR" ]; then
    printf '\nA execução parou no instalador (fase %s). Ele NÃO será reaberto sozinho.\n' "$FASE"
    menu_contingencia_instalador
    ORD_INICIAL=6
    executar_instalador
    conferencia_pos_instalador
    subir_e_validar
    return
  fi
  fluxo_principal
}

main() {
  configurar_modo_teste
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --executar) MODO="executar" ;;
      --dry-run) MODO="simulacao" ;;
      --retomar)
        [ "$#" -ge 2 ] || erro_uso "--retomar exige o run-id (ex.: atualizacao-2027-01-15_143022)"
        RETOMAR_ID="$2"; shift
        ;;
      --retomar=*) RETOMAR_ID="${1#--retomar=}" ;;
      --url)
        [ "$#" -ge 2 ] || erro_uso "--url exige o link do instalador"
        definir_link_argumento "$2"; shift
        ;;
      --url=*) definir_link_argumento "${1#--url=}" ;;
      --chamado)
        [ "$#" -ge 2 ] || erro_uso "--chamado exige um texto (rótulo do chamado/ambiente)"
        ROTULO="$2"; ROTULO_FLAG="$2"; shift
        ;;
      --chamado=*) ROTULO="${1#--chamado=}"; ROTULO_FLAG="$ROTULO" ;;
      --sha256)
        [ "$#" -ge 2 ] || erro_uso "--sha256 exige o checksum SHA-256 esperado do ZIP"
        CHECKSUM_ESPERADO="$2"; CHECKSUM_FLAG="$2"; shift
        ;;
      --sha256=*) CHECKSUM_ESPERADO="${1#--sha256=}"; CHECKSUM_FLAG="$CHECKSUM_ESPERADO" ;;
      --validar-url)
        [ "$#" -ge 2 ] || erro_uso "--validar-url exige a URL de validação do ambiente"
        URL_VALIDACAO="$2"; VALIDACAO_VIA_FLAG=1; shift
        ;;
      --validar-url=*) URL_VALIDACAO="${1#--validar-url=}"; VALIDACAO_VIA_FLAG=1 ;;
      --app)
        [ "$#" -ge 2 ] || erro_uso "--app exige o diretório da aplicação"
        APP_DIR="$2"; APP_DIR_FLAG="$2"; shift
        ;;
      --app=*) APP_DIR="${1#--app=}"; APP_DIR_FLAG="$APP_DIR" ;;
      --instancia)
        [ "$#" -ge 2 ] || erro_uso "--instancia exige o nome da instância"
        INSTANCIA="$2"; INSTANCIA_FLAG="$2"; shift
        ;;
      --instancia=*) INSTANCIA="${1#--instancia=}"; INSTANCIA_FLAG="$INSTANCIA" ;;
      --ajuda|-h|--help) ajuda; exit 0 ;;
      --versao) printf 'atualiza-multicultivo.sh v%s\n' "$VERSAO_EXECUTAVEL"; exit 0 ;;
      --)
        shift
        if [ "$#" -gt 0 ]; then
          definir_link_argumento "$1"; shift
        fi
        [ "$#" -eq 0 ] || erro_uso "argumentos demais após o link: $1"
        break
        ;;
      --*) erro_uso "argumento desconhecido: $1" ;;
      *) definir_link_argumento "$1" ;;
    esac
    shift
  done
  if [ -n "$RETOMAR_ID" ]; then
    fluxo_retomar
  else
    fluxo_novo
  fi
}

definir_link_argumento() { # link posicional ou --url; duplicado é erro de uso
  if [ "$URL_VIA_ARG" -eq 1 ]; then
    erro_uso "link do instalador informado mais de uma vez; passe um único link"
  fi
  if [ -z "$1" ]; then
    erro_uso "link do instalador vazio"
  fi
  URL_INSTALADOR="$1"
  URL_VIA_ARG=1
}

main "$@"
