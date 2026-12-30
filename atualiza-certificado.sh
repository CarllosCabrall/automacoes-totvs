#!/usr/bin/env bash
# atualiza-certificado.sh
#
# Executavel INTERATIVO (wrapper fino) para atualizar o certificado do
# WebService do ERP (Protheus) no cacerts do PIMS Connector, pensado para
# quem esta no ticket/plantao: pergunta o nome do cliente e a URL, confere
# SEM alterar nada (dry-run do script nucleo), mostra um resumo simples,
# pede uma unica confirmacao consciente e so entao importa.
#
# Este script NAO duplica nem altera a logica de importacao: quem valida o
# certificado (SAN/hostname, validade, fingerprint), faz backup, importa,
# testa (TLS/Java), registra log e faz rollback e o script nucleo
# importa-certificado-pims.sh, localizado ao lado deste arquivo (ou via
# variavel IMPORTA_CERT_SCRIPT, apenas para testes).
#
# Protecoes do fluxo interativo:
#   - nada e importado sem confirmacao explicita (Enter = cancela);
#   - a execucao real vai amarrada ao fingerprint visto no dry-run
#     (--yes --expected-fingerprint <fp>): se o endpoint apresentar outro
#     certificado entre a conferencia e a importacao, o nucleo aborta;
#   - substituicao de certificado existente exige digitar SUBSTITUIR
#     (so entao --force e passado ao nucleo);
#   - da URL so segue adiante a origem https://host:porta/ (caminho e
#     query sao descartados e nunca exibidos/registrados);
#   - nome do cliente e apenas rotulo p/ conferencia e p/ o chamado:
#     nao vira --cliente nem alias;
#   - se a saida do dry-run nao puder ser interpretada, NAO executa
#     (fail-closed).
#
# Codigos de saida: os mesmos do nucleo (0 ok/ja estava, 2 dados invalidos,
# 3 certificado recusado, 4 cancelado/sem confirmacao, 5 alias existente
# com outro certificado, 6 importou mas teste pos falhou, 7 ambiente),
# 130/143 se interrompido (Ctrl-C/SIGTERM).
#
# Uso: veja --help. NAO execute em producao sem ler o README.md ao lado.

set -uo pipefail
export LC_ALL=C   # parse deterministico da saida (ASCII) do nucleo

VERSAO="1.0.0"
SOMENTE_DRY_RUN=0

# Estado global do fluxo
CLIENTE_ROTULO=""
HOST=""
PORTA="443"
ORIGEM=""
URL_SEM_ESQUEMA=0
MOTIVO=""
RESPOSTA=""
NUCLEO=""
JDK_ESCOLHIDO=""
FP_NOVO=""
FP_ATUAL=""
TITULAR=""
EMISSOR=""
VALIDADE_ATE=""
DIAS_RESTANTES=""
SAN_DNS=""
KEYSTORE_ALVO=""
SITUACAO=""            # nova | substituicao | ja-importado
ACAO="nao executada"
OOB="nao"              # conferencia de fingerprint fora de banda: sim|nao
BACKUP_INFO="(nao criado nesta execucao)"
LOG_INFO="(nao gerado nesta execucao)"
EXECUTANDO_NUCLEO=0
ECO_DESLIGADO=0
MOSTRAR_BLOCO_AO_CANCELAR=0
TMPDIR_WRAPPER=""
SAIDA_DRY=""
SAIDA_REAL=""

uso() {
  cat <<'EOF'
Uso:
  sudo ./atualiza-certificado.sh                    fluxo interativo completo
  sudo ./atualiza-certificado.sh --somente-dry-run  so confere, nao importa
  ./atualiza-certificado.sh --help                  esta ajuda
  ./atualiza-certificado.sh --versao                versao do wrapper

O que ele faz (pensado para o plantao, sem decorar flags):
  1. Pergunta o nome do cliente (rotulo do chamado) e a URL do web service
     recebida do suporte/chamado.
  2. Confere os dados lado a lado com voce (defesa contra URL de outro
     cliente) e roda uma conferencia SEM alterar nada (dry-run).
  3. Mostra um resumo simples do certificado (titular, emissor, validade,
     fingerprint, situacao do alias) e pede UMA confirmacao:
       - importacao nova: digitar "sim";
       - substituicao de certificado existente: digitar SUBSTITUIR.
     Enter ou qualquer outra resposta cancela, sem alterar nada.
  4. Importa chamando o script nucleo importa-certificado-pims.sh (ao lado
     deste arquivo), amarrado ao fingerprint conferido. Backup, testes
     TLS/Java, log e rollback sao do nucleo. Nao reinicia servico (nao
     precisa - confirmado).
  5. Mostra um bloco final pronto para colar no chamado.

Observacoes:
  - Da URL so o host:porta importa; caminho e query sao descartados.
  - URL http nao e aceita (certificado TLS nao se obtem de http).
  - A senha do cacerts nunca e perguntada aqui: vale o mecanismo do nucleo
    (padrao publico, variavel CACERTS_STOREPASS ou --storepass-file no
    nucleo). Se este ambiente trocou a senha, rode ja como root com o
    ambiente preservado conforme a politica do sudo, ou use o nucleo direto.
  - Nao e ferramenta de automacao: exige terminal interativo. Para automacao
    use o nucleo com --yes + --expected-fingerprint (conferencia fora de banda).
  - Variavel IMPORTA_CERT_SCRIPT troca o caminho do nucleo (SO para testes;
    um aviso e exibido quando ela esta definida).

Codigos de saida: 0 ok/ja estava | 2 dados invalidos | 3 certificado
recusado | 4 cancelado/sem confirmacao | 5 alias com outro certificado |
6 importou mas teste pos falhou (NAO considere resolvido) | 7 ambiente |
130/143 interrompido.
EOF
}

# ------------------------------------------------------------------ utilidades
aparar() { # remove espacos/tabs das pontas; imprime o resultado
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}
minusculas() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
maiusculas() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }

limpar_temporarios() {
  if [[ -n "$TMPDIR_WRAPPER" && -d "$TMPDIR_WRAPPER" ]]; then
    rm -rf "$TMPDIR_WRAPPER"
  fi
}

bloco_final() { # $1 = texto do resultado
  printf '\n===== Resumo para colar no chamado =====\n'
  printf 'Cliente: %s\n' "${CLIENTE_ROTULO:-(nao informado)}"
  printf 'Host: %s\n' "${HOST:+$HOST:$PORTA}"
  printf 'Acao: %s (alias protheus)\n' "$ACAO"
  printf 'Fingerprint SHA-256: %s\n' "${FP_NOVO:-(nao obtido)}"
  if [[ "$SITUACAO" == "substituicao" && -n "$FP_ATUAL" ]]; then
    printf 'Fingerprint anterior: %s\n' "$FP_ATUAL"
  fi
  printf 'Conferencia de fingerprint fora de banda: %s\n' "$OOB"
  printf 'Backup do cacerts: %s\n' "$BACKUP_INFO"
  printf 'Log: %s\n' "$LOG_INFO"
  printf 'Resultado: %s\n' "$1"
  printf '========================================\n'
}

restaurar_eco() {
  if [[ "$ECO_DESLIGADO" -eq 1 ]]; then
    stty echo 2>/dev/null || true
    ECO_DESLIGADO=0
  fi
}

cancelar() { # $1 = codigo (4 cancelamento, 130/143 interrupcao); $2 = mensagem
  local codigo="$1" mensagem="$2"
  restaurar_eco
  printf '\n%s\n' "$mensagem"
  printf 'Nada foi importado nesta execucao pelo wrapper (se o nucleo ja estava importando, vale a mensagem de rollback dele acima).\n'
  if [[ "$MOSTRAR_BLOCO_AO_CANCELAR" -eq 1 ]]; then
    ACAO="cancelada pelo operador"
    bloco_final "CANCELADO pelo operador; nenhuma importacao foi feita."
  fi
  exit "$codigo"
}

ao_interromper() { # $1 = codigo
  if [[ "$EXECUTANDO_NUCLEO" -eq 1 ]]; then
    # O nucleo tambem recebeu o sinal e cuida do rollback; o wrapper so
    # traduz o resultado quando ele voltar. Nao matar o nucleo por aqui.
    printf '\nInterrupcao recebida; aguardando o script nucleo encerrar (ele faz rollback se ja tiver mexido no cacerts)...\n'
    return 0
  fi
  cancelar "$1" "Interrompido (Ctrl-C/sinal). Cancelando sem alterar nada."
}
trap 'ao_interromper 130' INT
trap 'ao_interromper 143' TERM
trap limpar_temporarios EXIT

ler_linha() { # le uma linha p/ RESPOSTA; retorna 1 em EOF sem texto
  RESPOSTA=""
  if IFS= read -r RESPOSTA; then
    return 0
  fi
  [[ -n "$RESPOSTA" ]] && return 0   # texto parcial seguido de EOF: aceita
  return 1
}

perguntar_sim_nao() { # $1 = pergunta; 0=sim, 1=nao (padrao), 2=EOF
  printf '%s [s/N] ' "$1"
  ler_linha || return 2
  case "$(minusculas "$(aparar "$RESPOSTA")")" in
    s|sim) return 0 ;;
    *) return 1 ;;
  esac
}

# ------------------------------------------------------------- validacao nome
validar_nome() { # $1 = nome ja aparado; define MOTIVO se invalido
  local nome="$1" caracteres re
  MOTIVO=""
  # Conta caracteres UTF-8 (bytes menos os bytes de continuacao).
  caracteres="$(printf '%s' "$nome" | tr -d '\200-\277' | wc -c)"
  caracteres="$(aparar "$caracteres")"
  if (( caracteres < 2 || caracteres > 60 )); then
    MOTIVO="o nome deve ter de 2 a 60 caracteres (recebi $caracteres)."
    return 1
  fi
  # Letras (incl. acentuadas), numeros, espaco, hifen, sublinhado e ponto.
  # Sem barra, sem comecar com hifen/ponto, sem metacaractere de shell.
  re=$'^[A-Za-z0-9\xc0-\xff][A-Za-z0-9 _.\x80-\xff-]*$'
  if [[ ! "$nome" =~ $re ]]; then
    MOTIVO="use apenas letras, numeros, espacos, hifen, sublinhado e ponto, comecando por letra/numero (sem barra nem simbolos)."
    return 1
  fi
  return 0
}

perguntar_nome() {
  local tentativa nome
  for tentativa in 1 2 3; do
    printf 'Nome do cliente (como esta no chamado): '
    ler_linha || cancelar 4 "Fim da entrada (EOF). Cancelando sem alterar nada."
    nome="$(aparar "$RESPOSTA")"
    while [[ "$nome" == *"  "* ]]; do nome="${nome//  / }"; done
    if validar_nome "$nome"; then
      CLIENTE_ROTULO="$nome"
      return 0
    fi
    printf 'Nome invalido: %s\n' "$MOTIVO"
    [[ "$tentativa" -lt 3 ]] && printf 'Tente de novo (tentativa %s de 3).\n' "$((tentativa + 1))"
  done
  printf 'Nome invalido 3 vezes. Abortando sem alterar nada; confira o chamado e rode de novo.\n'
  exit 2
}

# -------------------------------------------------------------- validacao URL
validar_url() { # $1 = texto colado; define HOST/PORTA/ORIGEM ou MOTIVO.
  # NUNCA ecoa a entrada: caminho/query podem conter token.
  local bruto="$1" resto esquema autoridade host porta rotulo
  MOTIVO=""; URL_SEM_ESQUEMA=0
  bruto="$(aparar "$bruto")"
  # Aspas ao redor, tipicas de colagem de chamado: remove uma camada.
  if [[ ${#bruto} -ge 2 ]]; then
    if { [[ "$bruto" == \"*\" ]] || [[ "$bruto" == \'*\' ]]; }; then
      bruto="$(aparar "${bruto:1:${#bruto}-2}")"
    fi
  fi
  if [[ -z "$bruto" ]]; then
    MOTIVO="a URL esta vazia."
    return 1
  fi
  if [[ "$bruto" == *[[:space:]]* || "$bruto" == *[[:cntrl:]]* ]]; then
    MOTIVO="a URL contem espacos ou caracteres de controle no meio; cole a URL inteira, sem quebras."
    return 1
  fi
  if [[ "$bruto" == *"://"* ]]; then
    esquema="$(minusculas "${bruto%%://*}")"
    resto="${bruto#*://}"
    if [[ "$esquema" == "http" ]]; then
      MOTIVO="esta URL e http, e certificado TLS nao se obtem de http. Provavel URL errada no chamado: peca ao suporte a URL https do web service. Nao vou trocar http por https por conta propria."
      return 1
    fi
    if [[ "$esquema" != "https" ]]; then
      MOTIVO="esquema nao aceito (esperado https)."
      return 1
    fi
  else
    # So o host (com ou sem caminho): proponho https e mostro no resumo.
    URL_SEM_ESQUEMA=1
    resto="$bruto"
  fi
  autoridade="${resto%%/*}"
  autoridade="${autoridade%%\?*}"
  autoridade="${autoridade%%#*}"
  if [[ -z "$autoridade" ]]; then
    MOTIVO="nao encontrei o host na URL."
    return 1
  fi
  if [[ "$autoridade" == *"@"* ]]; then
    MOTIVO="URL com usuario/senha embutidos nao e aceita; cole apenas a URL do web service, sem credenciais."
    return 1
  fi
  if [[ "$autoridade" == *"["* || "$autoridade" == *"]"* ]]; then
    MOTIVO="host entre colchetes (IPv6) nao e suportado; informe o nome DNS do cliente."
    return 1
  fi
  host="$autoridade"; porta="443"
  if [[ "$autoridade" == *:* ]]; then
    host="${autoridade%%:*}"
    porta="${autoridade##*:}"
    if [[ "$host" == *:* || -z "$porta" ]]; then
      MOTIVO="host:porta malformado na URL."
      return 1
    fi
    if [[ ! "$porta" =~ ^[0-9]+$ ]]; then
      MOTIVO="a porta da URL nao e um numero."
      return 1
    fi
    if (( ${#porta} > 5 )); then
      # Sem isto, numero gigante transborda a aritmetica do bash (2^64)
      # e pode "virar" uma porta valida diferente da colada.
      MOTIVO="porta fora do intervalo 1-65535."
      return 1
    fi
    porta=$((10#$porta))
    if (( porta < 1 || porta > 65535 )); then
      MOTIVO="porta fora do intervalo 1-65535."
      return 1
    fi
  fi
  host="$(minusculas "$host")"
  host="${host%.}"
  if [[ ! "$host" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$ ]]; then
    MOTIVO="host invalido (esperado nome DNS, ex.: protheus.cliente-exemplo.invalid)."
    return 1
  fi
  if (( ${#host} > 253 )); then
    MOTIVO="host longo demais (maximo 253 caracteres)."
    return 1
  fi
  local IFS='.'
  for rotulo in $host; do
    if (( ${#rotulo} > 63 )); then
      MOTIVO="um trecho do host passa de 63 caracteres; confira a URL colada."
      return 1
    fi
  done
  unset IFS
  HOST="$host"
  PORTA="$porta"
  ORIGEM="https://$HOST:$PORTA/"
  return 0
}

perguntar_url() {
  local tentativa leu
  for tentativa in 1 2 3; do
    # Sem eco: caminho/query da URL colada podem conter token e nao devem
    # ficar na tela/scrollback. O resumo seguinte mostra so host:porta.
    printf 'Cole a URL do web service do cliente (recebida do suporte/chamado; a colagem nao aparece na tela):\n> '
    if stty -echo 2>/dev/null; then ECO_DESLIGADO=1; fi
    ler_linha; leu=$?
    restaurar_eco
    printf '\n'
    [[ "$leu" -ne 0 ]] && cancelar 4 "Fim da entrada (EOF). Cancelando sem alterar nada."
    if validar_url "$RESPOSTA"; then
      return 0
    fi
    printf 'URL nao aceita: %s\n' "$MOTIVO"
    [[ "$tentativa" -lt 3 ]] && printf 'Tente de novo (tentativa %s de 3).\n' "$((tentativa + 1))"
  done
  printf 'URL invalida 3 vezes. Abortando sem alterar nada; confira a URL com o suporte e rode de novo.\n'
  exit 2
}

confirmar_dados() {
  # Resumo nome x host + confirmacao; permite corrigir (max. 3 ciclos).
  local ciclo rc
  for ciclo in 1 2 3; do
    printf '\nConfira os dados:\n'
    printf '  Cliente......: %s\n' "$CLIENTE_ROTULO"
    printf '  Host.........: %s:%s\n' "$HOST" "$PORTA"
    if [[ "$URL_SEM_ESQUEMA" -eq 1 ]]; then
      printf '  (voce colou so o host; vou usar https://%s:%s/)\n' "$HOST" "$PORTA"
    fi
    printf '  (o caminho da URL nao e usado; so o host importa para o certificado)\n'
    perguntar_sim_nao 'O nome do cliente e o host sao do mesmo chamado?'
    rc=$?
    [[ "$rc" -eq 0 ]] && return 0
    [[ "$rc" -eq 2 ]] && cancelar 4 "Fim da entrada (EOF). Cancelando sem alterar nada."
    perguntar_sim_nao 'Quer corrigir o nome/URL?'
    rc=$?
    [[ "$rc" -eq 2 ]] && cancelar 4 "Fim da entrada (EOF). Cancelando sem alterar nada."
    [[ "$rc" -ne 0 ]] && cancelar 4 "Cancelado na conferencia dos dados."
    [[ "$ciclo" -eq 3 ]] && break
    perguntar_nome
    perguntar_url
  done
  printf 'Muitas correcoes seguidas. Abortando sem alterar nada; confira o chamado e rode de novo.\n'
  exit 2
}

# ------------------------------------------------------------------- o nucleo
rodar_nucleo() { # $1 = arquivo p/ capturar a saida; resto = argumentos
  local captura="$1"; shift
  local rc
  EXECUTANDO_NUCLEO=1
  "$NUCLEO" "$@" 2>&1 | tee "$captura"
  rc="${PIPESTATUS[0]}"
  EXECUTANDO_NUCLEO=0
  return "$rc"
}

extrair_campo() { # $1 = arquivo, $2 = rotulo literal antes de ': '
  # Ancorado ao prefixo de log do nucleo ([data hora] rotulo): o titular/SAN
  # vem do certificado (endpoint ainda nao confiavel) e nao pode forjar
  # campos nem frases-gatilho dentro do proprio texto.
  sed -n "s/^\[[^]]*\] *$2 *: //p" "$1" 2>/dev/null | head -n 1
}

sem_controle() { # remove caracteres de controle (ANSI etc.) p/ exibicao
  printf '%s' "$1" | tr -d '\000-\037\177'
}

fingerprint_valido() { # $1 = fingerprint com dois-pontos
  [[ "$(maiusculas "$1")" =~ ^([0-9A-F]{2}:){31}[0-9A-F]{2}$ ]]
}
normalizar_fp() { printf '%s' "$1" | tr -d ': ' | tr '[:lower:]' '[:upper:]'; }

interpretar_dry_run() { # $1 = arquivo de saida; 0 = resumo montado
  local saida="$1" fps qtd validade_linha faltando=""
  FP_NOVO=""; FP_ATUAL=""; TITULAR=""; EMISSOR=""; VALIDADE_ATE=""
  DIAS_RESTANTES=""; SAN_DNS=""; KEYSTORE_ALVO=""; SITUACAO=""

  fps="$(sed -n 's/^\[[^]]*\] *Fingerprint SHA256: \([0-9A-Fa-f:]*\).*/\1/p' "$saida" 2>/dev/null)"
  qtd="$(printf '%s\n' "$fps" | grep -c . || true)"
  if [[ "$qtd" -eq 1 ]] && fingerprint_valido "$fps"; then
    FP_NOVO="$(maiusculas "$fps")"
  fi
  TITULAR="$(extrair_campo "$saida" 'Titular (subject)')"
  EMISSOR="$(extrair_campo "$saida" 'Emissor (issuer)')"
  validade_linha="$(sed -n 's/^\[[^]]*\] *Validade *: //p' "$saida" | grep ' ate ' | head -n 1)"
  VALIDADE_ATE="${validade_linha##* ate }"
  DIAS_RESTANTES="$(sed -n 's/^\[[^]]*\] *Validade restante: ~\([0-9]*\) dia.*/\1/p' "$saida" | head -n 1)"
  SAN_DNS="$(extrair_campo "$saida" 'SAN DNS')"
  KEYSTORE_ALVO="$(extrair_campo "$saida" 'Keystore alvo')"

  if grep -qE '^\[[^]]*\] O certificado apresentado JA esta importado' "$saida"; then
    SITUACAO="ja-importado"
    FP_ATUAL="$FP_NOVO"
  elif grep -qE "^\[[^]]*\] Alias 'protheus' ainda nao existe no cacerts" "$saida"; then
    SITUACAO="nova"
  elif grep -qE "^\[[^]]*\] Alias 'protheus' ja existe no cacerts" "$saida"; then
    FP_ATUAL="$(sed -n "s/^\[[^]]*\] Alias 'protheus' ja existe no cacerts\. Fingerprint atual: \([0-9A-Fa-f:]*\).*/\1/p" "$saida" | head -n 1)"
    if [[ -n "$FP_ATUAL" ]] && fingerprint_valido "$FP_ATUAL"; then
      FP_ATUAL="$(maiusculas "$FP_ATUAL")"
      if [[ "$(normalizar_fp "$FP_ATUAL")" == "$(normalizar_fp "$FP_NOVO")" ]]; then
        SITUACAO="ja-importado"
      else
        SITUACAO="substituicao"
      fi
    fi
    # Fingerprint atual ilegivel: situacao fica vazia -> fail-closed abaixo.
  fi

  TITULAR="$(sem_controle "$TITULAR")"
  EMISSOR="$(sem_controle "$EMISSOR")"
  SAN_DNS="$(sem_controle "$SAN_DNS")"
  KEYSTORE_ALVO="$(sem_controle "$KEYSTORE_ALVO")"
  VALIDADE_ATE="$(sem_controle "$VALIDADE_ATE")"
  [[ -z "$FP_NOVO" ]] && faltando="$faltando fingerprint"
  [[ -z "$TITULAR" ]] && faltando="$faltando titular"
  [[ -z "$EMISSOR" ]] && faltando="$faltando emissor"
  [[ -z "$VALIDADE_ATE" || "$VALIDADE_ATE" == "$validade_linha" ]] && faltando="$faltando validade"
  [[ -z "$KEYSTORE_ALVO" ]] && faltando="$faltando keystore-alvo"
  [[ -z "$SITUACAO" ]] && faltando="$faltando situacao-do-alias"
  if [[ -n "$faltando" ]]; then
    printf '\nNao consegui interpretar a conferencia (dry-run) com seguranca; faltou:%s.\n' "$faltando"
    if grep -qE '^\[[^]]*\] (AVISO: )?nenhum cacerts localizado' "$saida"; then
      printf 'O nucleo nao localizou o cacerts nos caminhos conhecidos. Escale/informe o JDK do Connector (ver README); nao vou importar sem saber o destino.\n'
    else
      printf 'Por seguranca, NAO vou importar no escuro. Nada foi alterado; escale com a saida acima.\n'
    fi
    return 1
  fi
  return 0
}

mostrar_resumo_decisao() {
  printf '\n----- Conferencia concluida (nada foi alterado ainda) -----\n'
  printf 'Cliente......: %s\n' "$CLIENTE_ROTULO"
  printf 'Host.........: %s:%s\n' "$HOST" "$PORTA"
  printf 'Certificado..: titular %s\n' "$TITULAR"
  printf '               emissor  %s\n' "$EMISSOR"
  if [[ "$DIAS_RESTANTES" =~ ^[0-9]{1,6}$ ]]; then
    printf '               validade ate %s (~%s dias)\n' "$VALIDADE_ATE" "$DIAS_RESTANTES"
  else
    printf '               validade ate %s\n' "$VALIDADE_ATE"
  fi
  [[ -n "$SAN_DNS" ]] && printf '               SAN DNS  %s\n' "$SAN_DNS"
  printf 'Fingerprint..: %s (SHA-256)\n' "$FP_NOVO"
  case "$SITUACAO" in
    nova)
      printf "Situacao.....: alias 'protheus' ainda nao existe - importacao nova\n" ;;
    substituicao)
      printf "Situacao.....: alias 'protheus' ja existe com OUTRO certificado\n"
      printf '               atual: %s\n' "$FP_ATUAL"
      printf '               novo:  %s\n' "$FP_NOVO"
      printf '               importar SUBSTITUI o atual (com backup previo)\n' ;;
    ja-importado)
      printf "Situacao.....: este certificado JA esta importado (alias 'protheus')\n" ;;
  esac
  printf 'Destino......: %s\n' "$KEYSTORE_ALVO"
  if [[ "$SITUACAO" != "ja-importado" ]]; then
    printf 'Sera feito...: backup do cacerts, importacao, testes TLS/Java\n'
    printf 'NAO sera feito: reiniciar servico (nao precisa - confirmado)\n'
  fi
  if [[ "$DIAS_RESTANTES" =~ ^[0-9]{1,6}$ ]] && (( DIAS_RESTANTES <= 30 )); then
    printf '*** ATENCAO: o certificado expira em ~%s dia(s). Importar a folha quebra na troca; planeje a renovacao com o suporte. ***\n' "$DIAS_RESTANTES"
  fi
  printf -- '------------------------------------------------------------\n'
}

traduzir_codigo() { # $1 = codigo, $2 = contexto (conferencia|importacao)
  local codigo="$1" contexto="$2"
  printf '\n'
  case "$codigo" in
    0) printf 'Resultado: OK.\n' ;;
    2) printf 'Resultado: dados invalidos (URL/host). Nada foi alterado. Corrija e rode de novo.\n' ;;
    3) printf 'Resultado: certificado RECUSADO na %s (host nao confere com o certificado, expirado, fingerprint divergente ou nao foi possivel obte-lo). Nada foi alterado. Confira a URL com o suporte; NAO tente forcar.\n' "$contexto" ;;
    4) printf 'Resultado: confirmacao recusada/ausente. Nada foi alterado. Rode de novo se for para importar.\n' ;;
    5) printf 'Resultado: o alias ja existe com outro certificado (provavel renovacao) e a substituicao nao foi confirmada/autorizada. Nada foi alterado nesta tentativa.\n' ;;
    6) printf '*** Resultado: o certificado FOI importado e MANTIDO, mas o teste pos-importacao (TLS/Java) FALHOU. NAO considere a integracao resolvida. Reexecute o Wizard de Diagnostico e investigue rede/protocolo/hostname. Rodar de novo nao retesta (sai como ja importado). ***\n' ;;
    7) printf 'Resultado: problema de ambiente (JDK/cacerts nao localizado ou ambiguo, permissao, senha do keystore, lock de outra execucao ou symlink recusado). Nada foi alterado. Siga a mensagem do nucleo acima; na duvida, escale.\n' ;;
    130|143) printf 'Resultado: interrompido. Se a importacao ja tinha comecado, confira acima a mensagem de rollback do nucleo e o backup antes de tentar de novo.\n' ;;
    *) printf 'Resultado: codigo inesperado (%s) do nucleo. Nao assuma sucesso nem falha parcial: escale com a saida acima.\n' "$codigo" ;;
  esac
}

escolher_jdk() { # $1 = saida do dry-run com as opcoes; 0 = escolheu
  local saida="$1" opcoes=() linha escolha i
  while IFS= read -r linha; do
    [[ -n "$linha" ]] && opcoes+=("$linha")
  done < <(sed -n 's/^\[[^]]*\] *--jdk-home \(.*\)   (cacerts:.*/\1/p' "$saida")
  if [[ "${#opcoes[@]}" -lt 2 ]]; then
    return 1
  fi
  for linha in "${opcoes[@]}"; do
    if [[ "$linha" == *[[:cntrl:]]* ]]; then
      printf 'Opcao de JDK com caracteres de controle; nao vou usa-la. Escale com a saida acima.\n'
      return 1
    fi
  done
  printf '\nHa mais de um JDK/cacerts neste servidor e eu nao vou adivinhar qual o servico do Connector usa.\n'
  printf 'Confirme qual JDK o servico usa (ex.: ps/systemctl); na duvida, cancele e escale.\n'
  for i in "${!opcoes[@]}"; do
    printf '  %s) --jdk-home %s\n' "$((i + 1))" "${opcoes[$i]}"
  done
  printf 'Numero do JDK correto (Enter cancela): '
  ler_linha || cancelar 4 "Fim da entrada (EOF). Cancelando sem alterar nada."
  escolha="$(aparar "$RESPOSTA")"
  if [[ "$escolha" =~ ^[0-9]{1,2}$ ]] && (( 10#$escolha >= 1 && 10#$escolha <= ${#opcoes[@]} )); then
    JDK_ESCOLHIDO="${opcoes[$((10#$escolha - 1))]}"
    printf 'JDK escolhido: %s. Refazendo a conferencia com ele...\n' "$JDK_ESCOLHIDO"
    return 0
  fi
  cancelar 4 "Nenhum JDK escolhido. Cancelando sem alterar nada."
}

conferir_fingerprint_oob() {
  # Pergunta opcional (recomendada na 1a vez). Define OOB=sim|nao.
  local rc tentativa colado
  OOB="nao"
  perguntar_sim_nao 'Voce tem o fingerprint informado pelo suporte para conferir?'
  rc=$?
  [[ "$rc" -eq 2 ]] && cancelar 4 "Fim da entrada (EOF). Cancelando sem alterar nada."
  if [[ "$rc" -ne 0 ]]; then
    printf 'Sem conferencia fora de banda: a confianca sera na primeira utilizacao (o certificado que o endpoint apresentou), como no processo manual. O fingerprint fica registrado no resumo do chamado.\n'
    return 0
  fi
  for tentativa in 1 2 3; do
    printf 'Cole o fingerprint SHA-256 informado pelo suporte: '
    ler_linha || cancelar 4 "Fim da entrada (EOF). Cancelando sem alterar nada."
    colado="$(normalizar_fp "$(aparar "$RESPOSTA")")"
    if [[ ! "$colado" =~ ^[0-9A-F]{64}$ ]]; then
      printf 'Formato invalido: esperado SHA-256 com 64 caracteres hexadecimais (com ou sem dois-pontos/espacos).\n'
      [[ "$tentativa" -lt 3 ]] && printf 'Tente de novo (tentativa %s de 3).\n' "$((tentativa + 1))"
      continue
    fi
    if [[ "$colado" != "$(normalizar_fp "$FP_NOVO")" ]]; then
      printf '\nFingerprint DIVERGENTE do informado pelo suporte.\n'
      printf '  Suporte...: %s\n' "$colado"
      printf '  Endpoint..: %s\n' "$(normalizar_fp "$FP_NOVO")"
      printf 'NAO importar. Confira com o suporte (URL/cliente errados? certificado trocado no servidor?). Nada foi alterado.\n'
      ACAO="nao executada (fingerprint divergente)"
      bloco_final "ABORTADO: fingerprint divergente do informado pelo suporte; nada foi importado."
      exit 3
    fi
    OOB="sim"
    printf 'Fingerprint confere com o informado pelo suporte.\n'
    return 0
  done
  printf 'Fingerprint invalido 3 vezes. Abortando sem alterar nada.\n'
  ACAO="nao executada (fingerprint nao conferido)"
  bloco_final "ABORTADO: nao foi possivel conferir o fingerprint fora de banda; nada foi importado."
  exit 2
}

confirmar_importacao() {
  if [[ "$SITUACAO" == "substituicao" ]]; then
    printf '\nPara SUBSTITUIR o certificado atual pelo novo, digite SUBSTITUIR: '
    ler_linha || cancelar 4 "Fim da entrada (EOF). Cancelando sem alterar nada."
    if [[ "$(aparar "$RESPOSTA")" != "SUBSTITUIR" ]]; then
      cancelar 4 "Substituicao nao confirmada (era preciso digitar SUBSTITUIR)."
    fi
  else
    printf '\nImportar este certificado agora? Digite "sim" para continuar: '
    ler_linha || cancelar 4 "Fim da entrada (EOF). Cancelando sem alterar nada."
    if [[ "$(minusculas "$(aparar "$RESPOSTA")")" != "sim" ]]; then
      cancelar 4 "Importacao nao confirmada."
    fi
  fi
}

# ------------------------------------------------------------------- preflight
preflight() {
  local dir_wrapper candidato
  # Resolve symlink do proprio wrapper: o nucleo fica ao lado do ALVO.
  dir_wrapper="$(cd -P -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]}")")" 2>/dev/null && pwd)"
  if [[ -n "${IMPORTA_CERT_SCRIPT:-}" ]]; then
    NUCLEO="$IMPORTA_CERT_SCRIPT"
    printf 'AVISO: IMPORTA_CERT_SCRIPT definido (%s): override de TESTE do script nucleo. Nao use em producao; remova-o do ambiente.\n' "$NUCLEO"
  else
    NUCLEO="$dir_wrapper/importa-certificado-pims.sh"
  fi
  if [[ ! -f "$NUCLEO" || ! -x "$NUCLEO" ]]; then
    printf 'ERRO: nao encontrei o script nucleo executavel em: %s\n' "$NUCLEO" >&2
    printf 'Ele deve ficar ao lado deste arquivo (%s), com permissao de execucao.\n' "$dir_wrapper" >&2
    printf 'Nada foi alterado. Restaure o par de scripts da mesma versao e rode de novo.\n' >&2
    exit 7
  fi
  if [[ "$(readlink -f -- "$NUCLEO" 2>/dev/null)" == "$(readlink -f -- "${BASH_SOURCE[0]}" 2>/dev/null)" ]]; then
    printf 'ERRO: o script nucleo aponta para este proprio wrapper; recusando recursao. Nada foi alterado.\n' >&2
    exit 7
  fi
  if [[ ! -t 0 ]]; then
    printf 'ERRO: este executavel e interativo e exige um terminal (stdin nao e terminal).\n' >&2
    printf 'Para automacao sem humano, use o nucleo direto com --yes + --expected-fingerprint (fingerprint conferido fora de banda): %s --help\n' "$NUCLEO" >&2
    exit 7
  fi
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    if [[ -n "${ATUALIZA_CERT_REEXEC_SUDO:-}" ]]; then
      printf 'ERRO: mesmo apos o sudo nao estou como root; nao vou insistir. Rode manualmente: sudo %s\n' "${BASH_SOURCE[0]}" >&2
      exit 7
    fi
    if ! command -v sudo >/dev/null 2>&1; then
      printf 'ERRO: preciso de root para escrever no cacerts e nao encontrei o sudo. Rode como root ou peca ao administrador.\n' >&2
      exit 7
    fi
    printf 'Preciso de root para escrever no cacerts; reexecutando via sudo (quem pede a senha e o proprio sudo)...\n'
    if [[ -n "${CACERTS_STOREPASS:-}" ]]; then
      printf 'AVISO: CACERTS_STOREPASS esta definida, mas o sudo normalmente nao a preserva. Se a senha deste ambiente nao e a padrao, rode ja com sudo preservando o ambiente conforme a politica local, ou use o nucleo com --storepass-file.\n'
    fi
    local args_sudo=(env "ATUALIZA_CERT_REEXEC_SUDO=1")
    [[ -n "${IMPORTA_CERT_SCRIPT:-}" ]] && args_sudo+=("IMPORTA_CERT_SCRIPT=$IMPORTA_CERT_SCRIPT")
    # Sem "--" depois das atribuicoes: o GNU env o trataria como comando.
    # O caminho e absoluto (readlink -f), entao nao vira opcao do env.
    exec sudo "${args_sudo[@]}" "$(readlink -f -- "${BASH_SOURCE[0]}")" "$@"
    printf 'ERRO: nao consegui reexecutar via sudo. Rode manualmente: sudo %s\n' "${BASH_SOURCE[0]}" >&2
    exit 7
  fi
  TMPDIR_WRAPPER="$(mktemp -d)" || { printf 'ERRO: nao consegui criar diretorio temporario.\n' >&2; exit 7; }
  chmod 700 "$TMPDIR_WRAPPER"
  SAIDA_DRY="$TMPDIR_WRAPPER/dry-run.txt"
  SAIDA_REAL="$TMPDIR_WRAPPER/execucao.txt"
  : >"$SAIDA_DRY"; : >"$SAIDA_REAL"
  chmod 600 "$SAIDA_DRY" "$SAIDA_REAL"
  # Lock proprio do wrapper (separado do lock do nucleo, sem deadlock):
  # serializa quem usa o wrapper entre a conferencia e a importacao.
  if [[ -d /volume/certs && -w /volume/certs ]] && command -v flock >/dev/null 2>&1; then
    if [[ -L /volume/certs/.atualiza-certificado.lock ]]; then
      printf 'AVISO: /volume/certs/.atualiza-certificado.lock e link simbolico; seguindo sem o lock do wrapper (o lock do nucleo continua valendo).\n'
    else
      exec 8>>/volume/certs/.atualiza-certificado.lock
      if ! flock -n 8; then
        printf 'ERRO: outro operador esta usando o atualiza-certificado neste servidor. Aguarde ele terminar e rode de novo; nao force.\n' >&2
        exit 7
      fi
    fi
  else
    printf 'AVISO: lock do wrapper indisponivel (/volume/certs ausente/nao gravavel ou sem flock); seguindo - o lock do nucleo continua protegendo a importacao.\n'
  fi
}

# ------------------------------------------------------------------------ main
main() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      -h|--help) uso; exit 0 ;;
      --versao) printf 'atualiza-certificado.sh %s (wrapper do importa-certificado-pims.sh)\n' "$VERSAO"; exit 0 ;;
      --somente-dry-run) SOMENTE_DRY_RUN=1 ;;
      *)
        printf 'Argumento desconhecido: %s\n\n' "$arg" >&2
        uso >&2
        exit 2
        ;;
    esac
  done

  preflight "$@"

  printf '\nAtualizacao de certificado - PIMS Connector\n'
  printf 'Vou perguntar o cliente e a URL, conferir sem alterar nada (dry-run)\n'
  printf 'e so importar depois da sua confirmacao. Ctrl-C cancela a qualquer momento.\n\n'

  perguntar_nome
  perguntar_url
  confirmar_dados

  local correcoes_url=0 oferta_corrida_usada=0
  local rc rc_pergunta args_dry args_real backup_extraido
  while true; do
    # ---- conferencia (dry-run), com escolha de JDK se ambiguo
    while true; do
      args_dry=(--url "$ORIGEM" --dry-run)
      [[ -n "$JDK_ESCOLHIDO" ]] && args_dry+=(--jdk-home "$JDK_ESCOLHIDO")
      printf '\nConferindo sem alterar nada (dry-run)...\n\n'
      rodar_nucleo "$SAIDA_DRY" "${args_dry[@]}"
      rc=$?
      if [[ "$rc" -eq 7 && -z "$JDK_ESCOLHIDO" ]] \
         && grep -qE '^\[[^]]*\] Mais de um JDK/cacerts encontrado' "$SAIDA_DRY"; then
        MOSTRAR_BLOCO_AO_CANCELAR=1
        escolher_jdk "$SAIDA_DRY" && continue
      fi
      break
    done

    MOSTRAR_BLOCO_AO_CANCELAR=1
    if [[ "$rc" -ne 0 ]]; then
      traduzir_codigo "$rc" "conferencia"
      # Erro de dados/certificado: oferecer corrigir a URL (limitado).
      if [[ ( "$rc" -eq 2 || "$rc" -eq 3 ) && "$correcoes_url" -lt 2 ]]; then
        perguntar_sim_nao 'Quer corrigir a URL e tentar de novo?'
        rc_pergunta=$?
        if [[ "$rc_pergunta" -eq 0 ]]; then
          correcoes_url=$((correcoes_url + 1))
          perguntar_url
          confirmar_dados
          continue
        fi
        [[ "$rc_pergunta" -eq 2 ]] && cancelar 4 "Fim da entrada (EOF). Cancelando sem alterar nada."
      fi
      ACAO="nao executada (falha na conferencia)"
      bloco_final "FALHA na conferencia (codigo $rc); nada foi importado. Veja a traducao acima."
      exit "$rc"
    fi

    if ! interpretar_dry_run "$SAIDA_DRY"; then
      ACAO="nao executada (conferencia nao interpretada)"
      bloco_final "ABORTADO por seguranca: nao foi possivel interpretar a conferencia; nada foi importado."
      exit 7
    fi

    mostrar_resumo_decisao

    if [[ "$SITUACAO" == "ja-importado" ]]; then
      ACAO="ja estava importado (nada a fazer)"
      printf 'Nada a fazer: o certificado ja esta no cacerts. Proximo passo: reexecutar o Wizard de Diagnostico (item WebService do ERP) para validar a integracao. Nao precisa reiniciar o servico. Obs.: repetir a importacao nao retesta TLS/Java.\n'
      bloco_final "OK - ja estava importado; proximo passo: Wizard de Diagnostico (WebService do ERP). Nao precisa reiniciar o servico."
      exit 0
    fi

    if [[ "$SOMENTE_DRY_RUN" -eq 1 ]]; then
      ACAO="somente conferencia (dry-run)"
      printf 'Modo somente-conferencia: nada foi importado. Para importar, rode sem --somente-dry-run.\n'
      bloco_final "OK - somente conferencia (dry-run); nada foi importado."
      exit 0
    fi

    conferir_fingerprint_oob
    confirmar_importacao

    # ---- execucao real, amarrada ao fingerprint conferido
    args_real=(--url "$ORIGEM" --yes --expected-fingerprint "$FP_NOVO")
    [[ "$SITUACAO" == "substituicao" ]] && args_real+=(--force)
    [[ -n "$JDK_ESCOLHIDO" ]] && args_real+=(--jdk-home "$JDK_ESCOLHIDO")
    printf '\nImportando agora (backup, importacao e testes pelo script nucleo)...\n\n'
    rodar_nucleo "$SAIDA_REAL" "${args_real[@]}"
    rc=$?

    backup_extraido="$(sem_controle "$(sed -n 's/^\[[^]]*\] *Backup do cacerts criado e verificado: //p' "$SAIDA_REAL" | head -n 1)")"
    [[ -n "$backup_extraido" ]] && BACKUP_INFO="$backup_extraido"
    if grep -qE '^\[[^]]*\] AVISO: .*seguindo SEM log em arquivo' "$SAIDA_REAL"; then
      LOG_INFO="(nao criado; ver aviso na saida do nucleo)"
    elif grep -qE '^\[[^]]*\] Inicio da importacao' "$SAIDA_REAL"; then
      LOG_INFO="/volume/certs/importa-certificado-pims.log"
    fi

    case "$SITUACAO" in
      nova) ACAO="importacao nova" ;;
      substituicao) ACAO="substituicao do certificado existente" ;;
    esac

    # Corrida: alias passou a existir entre a conferencia e a importacao.
    if [[ "$rc" -eq 5 && "$SITUACAO" == "nova" && "$oferta_corrida_usada" -eq 0 ]]; then
      traduzir_codigo "$rc" "importacao"
      printf 'O alias passou a existir entre a conferencia e a importacao (outro operador? renovacao em andamento?).\n'
      perguntar_sim_nao 'Quer refazer a conferencia para avaliar a substituicao com a confirmacao forte?'
      rc_pergunta=$?
      if [[ "$rc_pergunta" -eq 0 ]]; then
        oferta_corrida_usada=1
        OOB="nao"
        continue
      fi
      [[ "$rc_pergunta" -eq 2 ]] && cancelar 4 "Fim da entrada (EOF). Cancelando."
      bloco_final "FALHA (codigo 5): alias ja existe com outro certificado; nada foi substituido. Escale ou rode de novo para avaliar a substituicao."
      exit 5
    fi

    traduzir_codigo "$rc" "importacao"
    if [[ "$rc" -eq 0 ]]; then
      bloco_final "OK - importado e validado; proximo passo: reexecutar o Wizard de Diagnostico (item WebService do ERP). Nao precisa reiniciar o servico."
    elif [[ "$rc" -eq 6 ]]; then
      bloco_final "IMPORTADO, MAS TESTE POS FALHOU (codigo 6) - NAO considere resolvido. Wizard de Diagnostico + investigar rede/protocolo/hostname."
    else
      bloco_final "FALHA na importacao (codigo $rc); veja a traducao acima e a mensagem do nucleo (backup/rollback)."
    fi
    exit "$rc"
  done
}

main "$@"
