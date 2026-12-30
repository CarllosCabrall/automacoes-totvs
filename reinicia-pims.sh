#!/usr/bin/env bash
# reinicia-pims.sh — reinicia o PIMS usando o arquivo .run da instalação.
#
# Fluxo padrão: UMA única pergunta — qual é o início do diretório.
#   Padrão: /volume/TOTVSAgro/totvs_agro_multicultivo  (ENTER aceita)
# Algumas instalações têm outro começo; o resto da estrutura é sempre igual.
#
# Como ele trabalha (seguro, sem inventar comando):
#   1. Procura arquivos .run a partir do diretório informado
#      (profundidade limitada, sem seguir link simbólico para fora).
#   2. Mostra o que achou e o processo atual relacionado.
#   3. Só executa depois de confirmação digitada na tela.
#   4. Para com "stop" e sobe com "start" quando esses comandos são
#      detectáveis no uso/ajuda escritos dentro do próprio .run.
#      Se não der para detectar, ele mostra o comando candidato e só
#      continua se você confirmar digitando que sabe que o .run aceita
#      stop e start. Se só houver "restart" detectável, usa restart.
#   5. Espera o processo sumir (com tempo limite). NUNCA usa kill -9.
#      Se não parar no tempo, ele NÃO sobe outro e para para você olhar.
#   6. Sobe, confirma o processo no ar, mostra o log recente e
#      registra tudo em reinicia-pims.log ao lado deste script.
#
# Uso:
#   bash reinicia-pims.sh                     # pergunta o diretório
#   bash reinicia-pims.sh /outro/comeco       # sem pergunta (uso futuro)
#   bash reinicia-pims.sh --somente-descobrir [/outro/comeco]
#                                             # só mostra, não executa nada
#   bash reinicia-pims.sh --help
#
# Códigos de saída: 0 = reiniciou e confirmou (ou descoberta ok);
# 1 = cancelado/erro/não executou ou não parou; 2 = subiu o comando,
# mas o processo não foi confirmado no ar dentro do tempo de espera.

set -u
set -o pipefail

DIRETORIO_PADRAO="/volume/TOTVSAgro/totvs_agro_multicultivo"
PROFUNDIDADE_MAXIMA=5
ESPERA_PARAR="${REINICIA_PIMS_ESPERA_PARAR:-60}"
ESPERA_SUBIR="${REINICIA_PIMS_ESPERA_SUBIR:-60}"
ESPERA_COMANDO_START=20

# --- onde fica o log (ao lado do script; se não der, pasta atual, depois /tmp)
# Só cria o arquivo quando o script roda de verdade (não no --help).
PASTA_DO_SCRIPT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || pwd)"
LOG_ARQUIVO="$PASTA_DO_SCRIPT/reinicia-pims.log"
LOG_START="$PASTA_DO_SCRIPT/reinicia-pims-start.log"

inicializar_log() {
  if ! ( : >>"$LOG_ARQUIVO" ) 2>/dev/null; then
    if ( : >>"./reinicia-pims.log" ) 2>/dev/null; then
      LOG_ARQUIVO="$(pwd)/reinicia-pims.log"
      LOG_START="$(pwd)/reinicia-pims-start.log"
    else
      LOG_ARQUIVO="/tmp/reinicia-pims.log"
      LOG_START="/tmp/reinicia-pims-start.log"
      : >>"$LOG_ARQUIVO" 2>/dev/null || true
    fi
  fi
}

registrar() {
  # Só no arquivo de log, com data e hora.
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG_ARQUIVO" 2>/dev/null || true
}

dizer() {
  # Na tela e no log.
  printf '%s\n' "$*"
  registrar "$*"
}

mostrar_saida() {
  # Mostra um arquivo de saída (limitado) na tela e grava no log.
  local arquivo="$1" limite="${2:-100}"
  if [ -s "$arquivo" ]; then
    head -n "$limite" "$arquivo"
    head -n "$limite" "$arquivo" >>"$LOG_ARQUIVO" 2>/dev/null || true
  else
    dizer "  (sem saída do comando)"
  fi
}

uso() {
  cat <<'EOF'
reinicia-pims.sh — reinicia o PIMS usando o arquivo .run da instalação.

Uso:
  bash reinicia-pims.sh
      Pergunta UMA coisa: o início do diretório.
      Padrão: /volume/TOTVSAgro/totvs_agro_multicultivo (ENTER aceita,
      ou digite outro começo, se a instalação tiver nome diferente).

  bash reinicia-pims.sh /outro/comeco
      Usa o diretório informado, sem pergunta (para uso futuro).

  bash reinicia-pims.sh --somente-descobrir [/outro/comeco]
      Só descobre e mostra: arquivo .run, processo atual, comandos que
      seriam executados. Não para nem sobe nada. Bom para o primeiro uso.

  bash reinicia-pims.sh --help
      Mostra esta ajuda.

Segurança:
  - Procura o .run com profundidade limitada, sem seguir link simbólico.
  - Se achar 0 ou vários .run, ele lista e não executa nada sozinho:
    com vários, você escolhe o número; ENTER cancela.
  - Só executa após confirmação digitada na tela.
  - stop/start só são usados se forem detectáveis no uso/ajuda escritos
    dentro do .run; senão ele mostra o comando candidato e exige uma
    confirmação digitada de que você sabe que o .run aceita stop/start.
  - Nunca usa kill -9. Se o processo não parar no tempo limite, ele
    não sobe outro processo e para para você verificar.
  - Registra tudo em reinicia-pims.log ao lado deste script.

Tempos de espera (segundos, opcionais):
  REINICIA_PIMS_ESPERA_PARAR=60  REINICIA_PIMS_ESPERA_SUBIR=60
EOF
}

aparar() {
  # Tira espaços e aspas das pontas do que foi digitado/colado.
  local texto="$1"
  texto="${texto#"${texto%%[![:space:]]*}"}"
  texto="${texto%"${texto##*[![:space:]]}"}"
  case "$texto" in
    \"*\") texto="${texto#\"}"; texto="${texto%\"}" ;;
    \'*\') texto="${texto#\'}"; texto="${texto%\'}" ;;
  esac
  printf '%s' "$texto"
}

numero_valido() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
    *) [ "$1" -gt 0 ] ;;
  esac
}

# --- argumentos -------------------------------------------------------------
SOMENTE_DESCOBRIR=0
DIRETORIO_INFORMADO=""
for argumento in "$@"; do
  case "$argumento" in
    --help|-h)
      uso
      exit 0
      ;;
    --somente-descobrir)
      SOMENTE_DESCOBRIR=1
      ;;
    --*)
      echo "ERRO: opção desconhecida: $argumento" >&2
      echo "Veja: bash reinicia-pims.sh --help" >&2
      exit 1
      ;;
    *)
      if [ -n "$DIRETORIO_INFORMADO" ]; then
        echo "ERRO: informe só um diretório." >&2
        exit 1
      fi
      DIRETORIO_INFORMADO="$argumento"
      ;;
  esac
done

numero_valido "$ESPERA_PARAR" || ESPERA_PARAR=60
numero_valido "$ESPERA_SUBIR" || ESPERA_SUBIR=60

inicializar_log

# --- a única pergunta -------------------------------------------------------
if [ -z "$DIRETORIO_INFORMADO" ]; then
  echo "Reiniciar o PIMS"
  echo ""
  echo "Qual é o início do diretório da instalação?"
  echo "Padrão: $DIRETORIO_PADRAO"
  printf 'Aperte ENTER para usar o padrão ou digite outro começo: '
  IFS= read -r resposta || resposta=""
  resposta="$(aparar "$resposta")"
  if [ -n "$resposta" ]; then
    DIRETORIO_INFORMADO="$resposta"
  else
    DIRETORIO_INFORMADO="$DIRETORIO_PADRAO"
  fi
fi

# Aceita ~/... digitado.
case "$DIRETORIO_INFORMADO" in
  "~") DIRETORIO_INFORMADO="$HOME" ;;
  "~/"*) DIRETORIO_INFORMADO="$HOME/${DIRETORIO_INFORMADO#~/}" ;;
esac

# Tira a barra do final (menos se for só "/").
while [ "${#DIRETORIO_INFORMADO}" -gt 1 ] && [ "${DIRETORIO_INFORMADO%/}" != "$DIRETORIO_INFORMADO" ]; do
  DIRETORIO_INFORMADO="${DIRETORIO_INFORMADO%/}"
done

registrar "=== reinicia-pims iniciado (somente_descobrir=$SOMENTE_DESCOBRIR) ==="
registrar "Diretório informado: $DIRETORIO_INFORMADO"
registrar "Log: $LOG_ARQUIVO"

if [ ! -d "$DIRETORIO_INFORMADO" ]; then
  dizer "ERRO: este diretório não existe: $DIRETORIO_INFORMADO"
  dizer "Confira o começo do caminho e rode de novo. Nada foi executado."
  exit 1
fi

# Caminho real (resolve link do próprio diretório informado, se houver).
DIRETORIO_REAL="$(cd -- "$DIRETORIO_INFORMADO" 2>/dev/null && pwd -P)"
if [ -z "$DIRETORIO_REAL" ]; then
  dizer "ERRO: não consegui entrar neste diretório: $DIRETORIO_INFORMADO"
  dizer "Pode ser permissão. Nada foi executado."
  exit 1
fi

# Proteção: não procurar a partir de pasta genérica demais.
case "$DIRETORIO_REAL" in
  /|/tmp|/volume|/etc|/usr|/var|/home|/opt)
    dizer "ERRO: diretório genérico demais para procurar o .run: $DIRETORIO_REAL"
    dizer "Informe o início da instalação, por exemplo: $DIRETORIO_PADRAO"
    dizer "Nada foi executado."
    exit 1
    ;;
esac

dizer ""
dizer "Diretório de início: $DIRETORIO_INFORMADO"
if [ "$DIRETORIO_REAL" != "$DIRETORIO_INFORMADO" ]; then
  dizer "Caminho real:        $DIRETORIO_REAL"
fi
dizer "Procurando arquivos .run (até $PROFUNDIDADE_MAXIMA níveis, sem seguir link simbólico)..."

# --- descoberta segura do .run ----------------------------------------------
TMP_CANDIDATOS="$(mktemp)"
TMP_ERROS_FIND="$(mktemp)"
TMP_SAIDA="$(mktemp)"
trap 'rm -f "$TMP_CANDIDATOS" "$TMP_ERROS_FIND" "$TMP_SAIDA"' EXIT

# -P = não segue link simbólico (padrão do find, deixado explícito).
# -type f = só arquivo de verdade; .run que é link fica de fora de propósito.
find -P "$DIRETORIO_REAL" -maxdepth "$PROFUNDIDADE_MAXIMA" -type f -name '*.run' -print0 \
  2>"$TMP_ERROS_FIND" | tr '\0' '\n' | sort >"$TMP_CANDIDATOS"

CANDIDATOS=()
while IFS= read -r linha; do
  [ -n "$linha" ] && CANDIDATOS+=("$linha")
done <"$TMP_CANDIDATOS"

# Quem tem "pims" no nome aparece primeiro na lista (só ordenação).
if [ "${#CANDIDATOS[@]}" -gt 1 ]; then
  ORDENADOS=()
  for c in "${CANDIDATOS[@]}"; do
    case "$(basename -- "$c" | tr '[:upper:]' '[:lower:]')" in
      *pims*) ORDENADOS+=("$c") ;;
    esac
  done
  for c in "${CANDIDATOS[@]}"; do
    case "$(basename -- "$c" | tr '[:upper:]' '[:lower:]')" in
      *pims*) ;;
      *) ORDENADOS+=("$c") ;;
    esac
  done
  CANDIDATOS=("${ORDENADOS[@]}")
fi

if [ -s "$TMP_ERROS_FIND" ]; then
  dizer ""
  dizer "ATENÇÃO: a procura teve erros (pode ser permissão) e pode estar incompleta:"
  head -n 5 "$TMP_ERROS_FIND"
  head -n 5 "$TMP_ERROS_FIND" >>"$LOG_ARQUIVO" 2>/dev/null || true
fi

if [ "${#CANDIDATOS[@]}" -eq 0 ]; then
  dizer ""
  dizer "Não achei nenhum arquivo .run a partir de:"
  dizer "  $DIRETORIO_REAL"
  dizer "Confira se o começo do diretório está certo (algumas instalações"
  dizer "têm nome diferente) e se você tem permissão de leitura nas pastas."
  dizer "Nada foi executado."
  exit 1
fi

dizer ""
dizer "Arquivo(s) .run encontrado(s):"
indice=1
for c in "${CANDIDATOS[@]}"; do
  dizer "  $indice) ${c#"$DIRETORIO_REAL"/}"
  dizer "     $c"
  indice=$((indice + 1))
done

ARQUIVO_RUN=""
if [ "${#CANDIDATOS[@]}" -eq 1 ]; then
  ARQUIVO_RUN="${CANDIDATOS[0]}"
else
  dizer ""
  dizer "Achei mais de um .run e não vou adivinhar qual é o do PIMS."
  printf 'Digite o número do arquivo certo, ou ENTER para cancelar: '
  IFS= read -r escolha || escolha=""
  escolha="$(aparar "$escolha")"
  if ! numero_valido "$escolha" || [ "$escolha" -gt "${#CANDIDATOS[@]}" ]; then
    dizer "Cancelado. Nada foi executado."
    exit 1
  fi
  ARQUIVO_RUN="${CANDIDATOS[$((escolha - 1))]}"
  registrar "Usuário escolheu o candidato $escolha: $ARQUIVO_RUN"
fi

# O arquivo escolhido precisa estar dentro do diretório informado.
case "$ARQUIVO_RUN" in
  "$DIRETORIO_REAL"/*) ;;
  *)
    dizer "ERRO: o arquivo encontrado está fora do diretório informado. Nada foi executado."
    exit 1
    ;;
esac

NOME_RUN="$(basename -- "$ARQUIVO_RUN")"
PASTA_RUN="$(dirname -- "$ARQUIVO_RUN")"

dizer ""
dizer "Arquivo que será usado:"
dizer "  $ARQUIVO_RUN"
ls -l -- "$ARQUIVO_RUN" 2>/dev/null || true
ls -l -- "$ARQUIVO_RUN" >>"$LOG_ARQUIVO" 2>/dev/null || true
if command -v file >/dev/null 2>&1; then
  TIPO_RUN="$(file -b -- "$ARQUIVO_RUN" 2>/dev/null || true)"
  [ -n "$TIPO_RUN" ] && dizer "  Tipo: $TIPO_RUN"
fi

# Como o .run será chamado: direto, se tiver permissão de execução;
# se for script de texto sem permissão, chama com bash (mostrado na tela).
COMANDO_RUN=()
if [ -x "$ARQUIVO_RUN" ]; then
  COMANDO_RUN=("$ARQUIVO_RUN")
elif grep -Iq . "$ARQUIVO_RUN" 2>/dev/null; then
  dizer "  Aviso: o .run não tem permissão de execução, mas é script de texto;"
  dizer "  ele será chamado com bash, como mostrado nos comandos abaixo."
  COMANDO_RUN=(bash "$ARQUIVO_RUN")
else
  dizer "ERRO: o .run não tem permissão de execução e não é script de texto."
  dizer "Não vou mudar permissão sozinho. Se for o arquivo certo, ajuste com:"
  dizer "  chmod +x \"$ARQUIVO_RUN\""
  dizer "Nada foi executado."
  exit 1
fi

comando_texto() {
  # Mostra o comando exato, com aspas onde precisar.
  local parte
  for parte in "${COMANDO_RUN[@]}" "$1"; do
    printf '%q ' "$parte"
  done
  printf '\n'
}

# --- processo atual relacionado ---------------------------------------------
# "Forte": a linha do processo contém o diretório desta instalação ou o
# caminho completo do .run (com fronteira de caminho, para não confundir
# com outra instalação de nome parecido, ex.: ..._multicultivo2).
# "Fraco": só contém o nome do .run ou "pims" — pode ser de outra
# instalação; só mostro, nunca uso para decidir parar/subir e nunca
# mato processo nenhum.
listar_processos() {
  # $1 = forte ou fraco
  ps -eo pid=,ppid=,etime=,args= 2>/dev/null | awk \
    -v base="$DIRETORIO_REAL" -v run="$ARQUIVO_RUN" -v nome="$NOME_RUN" \
    -v eu="$$" -v marcador="REINICIA_PIMS_INTERNO" -v modo="$1" '
    function contem_caminho(linha, caminho,   pos, antes, depois) {
      pos = index(linha, caminho)
      if (!pos) return 0
      antes = (pos > 1) ? substr(linha, pos - 1, 1) : ""
      depois = substr(linha, pos + length(caminho), 1)
      if (antes != "" && antes !~ /[ \t"=:]/) return 0
      if (depois != "" && depois !~ /[ \t\/":;]/) return 0
      return 1
    }
    $1 == eu { next }
    index($0, marcador) { next }
    index($0, "reinicia-pims.sh") { next }
    {
      forte = contem_caminho($0, base) || contem_caminho($0, run)
      if (modo == "forte" && forte) print
      if (modo == "fraco" && !forte && (index($0, nome) || tolower($0) ~ /pims/)) print
    }
  '
}

processos_fortes() { listar_processos forte; }
processos_fracos() { listar_processos fraco; }

mostrar_processos() {
  local fortes fracos
  fortes="$(processos_fortes)"
  fracos="$(processos_fracos)"
  if [ -n "$fortes" ]; then
    dizer "Processo(s) relacionado(s) a esta instalação (PID PPID TEMPO COMANDO):"
    printf '%s\n' "$fortes"
    printf '%s\n' "$fortes" >>"$LOG_ARQUIVO" 2>/dev/null || true
  else
    dizer "Nenhum processo com este diretório na linha de comando."
    dizer "Pode já estar parado, ou rodar com outro nome/comando."
  fi
  if [ -n "$fracos" ]; then
    dizer "Outros processos com \"pims\" no nome (podem ser de outra instalação;"
    dizer "só estou mostrando, não vou mexer neles):"
    printf '%s\n' "$fracos"
    printf '%s\n' "$fracos" >>"$LOG_ARQUIVO" 2>/dev/null || true
  fi
}

dizer ""
mostrar_processos
PROCESSOS_ANTES="$(processos_fortes)"

# --- detectar stop/start/restart sem executar o .run -------------------------
# Lê só o começo do arquivo procurando o uso/ajuda escritos nele, por
# exemplo:  Uso: arquivo.run {start|stop|restart}   ou   start) ... ;;
# Não executa "--help" antes da confirmação: rodar arquivo desconhecido
# só para perguntar a ajuda poderia iniciar alguma coisa.
detectar_verbo() {
  local verbo="$1" trecho="$2"
  grep -a -q -E "(^|[^A-Za-z0-9_])${verbo}[[:space:]]*(\||\))|\{[^}]*[^A-Za-z0-9_]${verbo}([^A-Za-z0-9_]|$)[^}]*\}" "$trecho"
}

TMP_TRECHO="$(mktemp)"
trap 'rm -f "$TMP_CANDIDATOS" "$TMP_ERROS_FIND" "$TMP_SAIDA" "$TMP_TRECHO"' EXIT
head -c 1048576 -- "$ARQUIVO_RUN" 2>/dev/null | tr -d '\000' >"$TMP_TRECHO" || true

TEM_START=0; TEM_STOP=0; TEM_RESTART=0
detectar_verbo start   "$TMP_TRECHO" && TEM_START=1
detectar_verbo stop    "$TMP_TRECHO" && TEM_STOP=1
detectar_verbo restart "$TMP_TRECHO" && TEM_RESTART=1

EVIDENCIA="$(grep -a -n -E '(^|[^A-Za-z0-9_])(start|stop|restart)[[:space:]]*(\||\))|\{[^}]*(start|stop|restart)[^}]*\}' "$TMP_TRECHO" 2>/dev/null | head -n 5 | cut -c 1-200)"

MODO=""
if [ "$TEM_START" -eq 1 ] && [ "$TEM_STOP" -eq 1 ]; then
  MODO="stop-start"
elif [ "$TEM_RESTART" -eq 1 ]; then
  MODO="restart"
else
  MODO="nao-detectado"
fi

dizer ""
case "$MODO" in
  stop-start)
    dizer "Detectei no uso/ajuda dentro do .run que ele aceita stop e start."
    ;;
  restart)
    dizer "Detectei no uso/ajuda dentro do .run que ele aceita restart"
    dizer "(não detectei stop e start separados, então usarei restart)."
    ;;
  nao-detectado)
    dizer "ATENÇÃO: não consegui confirmar, pelo uso/ajuda dentro do .run,"
    dizer "quais comandos ele aceita (start=$TEM_START stop=$TEM_STOP restart=$TEM_RESTART)."
    dizer "O comando candidato seria stop e depois start, como abaixo."
    dizer "Só continue se você sabe que este .run aceita stop e start."
    ;;
esac
if [ -n "$EVIDENCIA" ]; then
  dizer "Trecho(s) encontrado(s) no arquivo:"
  printf '%s\n' "$EVIDENCIA" | sed 's/^/  /'
  printf '%s\n' "$EVIDENCIA" >>"$LOG_ARQUIVO" 2>/dev/null || true
fi
registrar "Modo: $MODO (start=$TEM_START stop=$TEM_STOP restart=$TEM_RESTART)"

dizer ""
dizer "Comando(s) que serão executados, nesta ordem:"
if [ "$MODO" = "restart" ]; then
  dizer "  1. $(comando_texto restart)"
else
  dizer "  1. $(comando_texto stop)"
  dizer "     (esperar o processo sumir, até ${ESPERA_PARAR}s; sem kill -9)"
  dizer "  2. $(comando_texto start)"
fi
dizer "Os comandos rodam a partir da pasta do .run: $PASTA_RUN"
dizer "Log deste script: $LOG_ARQUIVO"

if [ "$SOMENTE_DESCOBRIR" -eq 1 ]; then
  dizer ""
  dizer "Modo somente-descobrir: nada foi parado nem subido."
  exit 0
fi

# --- confirmação explícita ----------------------------------------------------
dizer ""
if [ "$MODO" = "nao-detectado" ]; then
  echo "Para executar mesmo assim, digite exatamente:"
  echo "  CONFIRMO STOP START"
  printf 'Qualquer outra coisa cancela: '
  IFS= read -r confirmacao || confirmacao=""
  if [ "$(aparar "$confirmacao")" != "CONFIRMO STOP START" ]; then
    dizer "Cancelado. Nada foi executado."
    exit 1
  fi
else
  printf 'Para reiniciar agora, digite REINICIAR (qualquer outra coisa cancela): '
  IFS= read -r confirmacao || confirmacao=""
  if [ "$(aparar "$confirmacao")" != "REINICIAR" ]; then
    dizer "Cancelado. Nada foi executado."
    exit 1
  fi
fi
registrar "Confirmação digitada pelo usuário."

# --- executar -----------------------------------------------------------------
executar_stop() {
  dizer ""
  dizer "Parando: $(comando_texto stop)"
  if command -v timeout >/dev/null 2>&1; then
    ( cd -- "$PASTA_RUN" && timeout "$ESPERA_PARAR" "${COMANDO_RUN[@]}" stop ) >"$TMP_SAIDA" 2>&1
  else
    ( cd -- "$PASTA_RUN" && "${COMANDO_RUN[@]}" stop ) >"$TMP_SAIDA" 2>&1
  fi
  CODIGO_STOP=$?
  mostrar_saida "$TMP_SAIDA"
  dizer "Comando stop terminou com código $CODIGO_STOP."
}

executar_subida() {
  # $1 = start ou restart. Roda em segundo plano com nohup e espera um
  # pouco: se o comando devolve o terminal (normal), pegamos o código;
  # se ele ficar rodando (serviço em primeiro plano), NÃO matamos —
  # deixamos rodando e confirmamos pelo processo.
  local verbo="$1" decorrido=0 tamanho_antes=0
  dizer ""
  dizer "Subindo: $(comando_texto "$verbo")"
  registrar "Saída do $verbo vai para: $LOG_START"
  # Lembra onde o arquivo de saída estava, para mostrar só o desta vez.
  [ -f "$LOG_START" ] && tamanho_antes="$(wc -c <"$LOG_START" 2>/dev/null || echo 0)"
  ( cd -- "$PASTA_RUN" && exec nohup "${COMANDO_RUN[@]}" "$verbo" >>"$LOG_START" 2>&1 ) &
  PID_SUBIDA=$!
  CODIGO_SUBIDA=""
  while [ "$decorrido" -lt "$ESPERA_COMANDO_START" ]; do
    if ! kill -0 "$PID_SUBIDA" 2>/dev/null; then
      wait "$PID_SUBIDA" 2>/dev/null
      CODIGO_SUBIDA=$?
      break
    fi
    sleep 1
    decorrido=$((decorrido + 1))
  done
  if [ -z "$CODIGO_SUBIDA" ]; then
    disown "$PID_SUBIDA" 2>/dev/null || true
    dizer "O comando $verbo continua executando (PID $PID_SUBIDA); não matei."
    dizer "Vou confirmar pelo processo no ar."
  else
    dizer "Comando $verbo terminou com código $CODIGO_SUBIDA."
  fi
  if [ -s "$LOG_START" ]; then
    dizer "Saída do $verbo nesta execução:"
    tail -c "+$((tamanho_antes + 1))" "$LOG_START" | tail -n 20
    tail -c "+$((tamanho_antes + 1))" "$LOG_START" | tail -n 20 >>"$LOG_ARQUIVO" 2>/dev/null || true
  fi
}

esperar_parar() {
  local decorrido=0 fortes
  fortes="$(processos_fortes)"
  if [ -z "$fortes" ]; then
    dizer "Processo relacionado não está mais no ar."
    return 0
  fi
  dizer "Esperando o processo parar (até ${ESPERA_PARAR}s, sem kill -9)..."
  while [ "$decorrido" -lt "$ESPERA_PARAR" ]; do
    sleep 2
    decorrido=$((decorrido + 2))
    fortes="$(processos_fortes)"
    if [ -z "$fortes" ]; then
      dizer "Processo parou."
      return 0
    fi
    printf '.'
  done
  echo ""
  return 1
}

esperar_subir() {
  local decorrido=0 fortes
  fortes="$(processos_fortes)"
  if [ -n "$fortes" ]; then
    return 0
  fi
  dizer "Esperando o processo subir (até ${ESPERA_SUBIR}s)..."
  while [ "$decorrido" -lt "$ESPERA_SUBIR" ]; do
    sleep 2
    decorrido=$((decorrido + 2))
    fortes="$(processos_fortes)"
    if [ -n "$fortes" ]; then
      return 0
    fi
    printf '.'
  done
  echo ""
  return 1
}

mostrar_logs_recentes() {
  dizer ""
  dizer "Log(s) recente(s) da instalação:"
  local lista arquivo epoch
  lista="$(find -P "$DIRETORIO_REAL" -maxdepth "$PROFUNDIDADE_MAXIMA" -type f -name '*.log' \
    -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n 4)"
  if [ -z "$lista" ]; then
    dizer "  Não achei arquivo .log até $PROFUNDIDADE_MAXIMA níveis a partir do diretório."
    return 0
  fi
  local mostrados=0
  while IFS=' ' read -r epoch arquivo; do
    [ -n "$arquivo" ] || continue
    # Não mostrar o log deste próprio script como se fosse do PIMS.
    [ "$arquivo" = "$LOG_ARQUIVO" ] && continue
    [ "$arquivo" = "$LOG_START" ] && continue
    mostrados=$((mostrados + 1))
    [ "$mostrados" -gt 2 ] && break
    dizer "  --- $arquivo"
    ls -l -- "$arquivo" 2>/dev/null || true
    tail -n 20 -- "$arquivo" 2>/dev/null || dizer "  (não consegui ler este log)"
    tail -n 20 -- "$arquivo" >>"$LOG_ARQUIVO" 2>/dev/null || true
  done <<EOF
$lista
EOF
  if [ "$mostrados" -eq 0 ]; then
    dizer "  Não achei arquivo .log da instalação (só o deste script)."
  fi
}

CODIGO_STOP=""
CODIGO_SUBIDA=""
PID_SUBIDA=""

if [ "$MODO" = "restart" ]; then
  executar_subida restart
else
  executar_stop
  if ! esperar_parar; then
    dizer ""
    dizer "ERRO: o processo ainda está no ar depois de ${ESPERA_PARAR}s."
    mostrar_processos
    dizer "Não usei kill -9 e NÃO subi outro processo (para não duplicar)."
    dizer "Verifique manualmente o que está segurando o processo e rode de novo."
    registrar "FALHA: processo não parou no tempo limite; start não executado."
    exit 1
  fi
  if [ "$CODIGO_STOP" -ne 0 ]; then
    if [ -n "$PROCESSOS_ANTES" ]; then
      dizer "Aviso: o stop retornou código $CODIGO_STOP, mas o processo sumiu."
      dizer "Vou subir mesmo assim, como confirmado."
    else
      dizer "Aviso: o stop retornou código $CODIGO_STOP e já não havia processo"
      dizer "relacionado no ar (pode já estar parado). Vou subir, como confirmado."
    fi
  fi
  executar_subida start
fi

if [ -n "$CODIGO_SUBIDA" ] && [ "$CODIGO_SUBIDA" -ne 0 ]; then
  dizer ""
  dizer "ERRO: o comando de subida retornou código $CODIGO_SUBIDA."
  mostrar_processos
  mostrar_logs_recentes
  dizer "Não tentei de novo sozinho. Veja o log acima e o log do script:"
  dizer "  $LOG_ARQUIVO"
  registrar "FALHA: subida retornou código $CODIGO_SUBIDA."
  exit 1
fi

# --- confirmar que subiu -------------------------------------------------------
if esperar_subir; then
  dizer ""
  dizer "Confirmado: processo relacionado está no ar."
  mostrar_processos
  mostrar_logs_recentes
  dizer ""
  dizer "Pronto: PIMS reiniciado."
  dizer "Log completo: $LOG_ARQUIVO"
  registrar "SUCESSO: processo confirmado no ar."
  exit 0
else
  dizer ""
  dizer "ATENÇÃO: o comando de subida foi executado, mas não confirmei"
  dizer "processo relacionado no ar dentro de ${ESPERA_SUBIR}s."
  dizer "Pode demorar mais para subir, ou rodar com outro nome/comando."
  mostrar_processos
  mostrar_logs_recentes
  dizer "Não tentei de novo sozinho. Confira manualmente e veja o log:"
  dizer "  $LOG_ARQUIVO"
  registrar "ATENÇÃO: subida executada sem confirmação de processo."
  exit 2
fi
