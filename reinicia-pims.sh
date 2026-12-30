#!/usr/bin/env bash
# reinicia-pims.sh — reinicia o ambiente pelo wildfly-init-standalone.sh.
# UMA pergunta só: o início do diretório (padrão abaixo, ENTER aceita).
# Localiza o wildfly-init-standalone.sh a partir desse diretório, mostra o
# caminho, pede confirmação digitada, para (stop), espera o processo sumir
# sem kill forçado, sobe (start), confirma no ar e mostra o log recente.
#
# Uso:
#   bash reinicia-pims.sh
#   bash reinicia-pims.sh /outro/comeco
#   bash reinicia-pims.sh --somente-descobrir [/outro/comeco]

set -u
set -o pipefail

DIRETORIO_PADRAO="/volume/TOTVSAgro/totvs_agro_multicultivo"
NOME_SCRIPT="wildfly-init-standalone.sh"
PROFUNDIDADE=6
ESPERA_PARAR="${REINICIA_PIMS_ESPERA_PARAR:-60}"
ESPERA_SUBIR="${REINICIA_PIMS_ESPERA_SUBIR:-60}"

PASTA_DO_SCRIPT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || pwd)"
LOG_ARQUIVO="$PASTA_DO_SCRIPT/reinicia-pims.log"
( : >>"$LOG_ARQUIVO" ) 2>/dev/null || LOG_ARQUIVO="/tmp/reinicia-pims.log"

registrar() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG_ARQUIVO" 2>/dev/null || true; }
dizer() { printf '%s\n' "$*"; registrar "$*"; }

uso() {
  cat <<EOF
reinicia-pims.sh — reinicia o ambiente pelo $NOME_SCRIPT.

Uso:
  bash reinicia-pims.sh
      Pergunta UMA coisa: o início do diretório.
      Padrão: $DIRETORIO_PADRAO (ENTER aceita, ou digite outro começo).

  bash reinicia-pims.sh /outro/comeco
      Usa o diretório informado, sem pergunta.

  bash reinicia-pims.sh --somente-descobrir [/outro/comeco]
      Só localiza e mostra o $NOME_SCRIPT e o processo atual.
      Não para nem sobe nada.

Segurança: confirmação digitada antes de reiniciar, stop antes do start,
espera o processo sumir sem kill forçado e registra em reinicia-pims.log.
EOF
}

aparar() {
  local t="$1"
  t="${t#"${t%%[![:space:]]*}"}"; t="${t%"${t##*[![:space:]]}"}"
  case "$t" in \"*\") t="${t#\"}"; t="${t%\"}" ;; \'*\') t="${t#\'}"; t="${t%\'}" ;; esac
  printf '%s' "$t"
}

SOMENTE_DESCOBRIR=0
DIRETORIO=""
for a in "$@"; do
  case "$a" in
    --help|-h) uso; exit 0 ;;
    --somente-descobrir) SOMENTE_DESCOBRIR=1 ;;
    --*) echo "ERRO: opção desconhecida: $a" >&2; exit 1 ;;
    *) [ -n "$DIRETORIO" ] && { echo "ERRO: informe só um diretório." >&2; exit 1; }; DIRETORIO="$a" ;;
  esac
done

if [ -z "$DIRETORIO" ]; then
  echo "Reiniciar o PIMS"
  echo ""
  echo "Qual é o início do diretório da instalação?"
  echo "Padrão: $DIRETORIO_PADRAO"
  printf 'Aperte ENTER para usar o padrão ou digite outro começo: '
  IFS= read -r resposta || resposta=""
  resposta="$(aparar "$resposta")"
  DIRETORIO="${resposta:-$DIRETORIO_PADRAO}"
fi

case "$DIRETORIO" in "~") DIRETORIO="$HOME" ;; "~/"*) DIRETORIO="$HOME/${DIRETORIO#~/}" ;; esac
while [ "${#DIRETORIO}" -gt 1 ] && [ "${DIRETORIO%/}" != "$DIRETORIO" ]; do DIRETORIO="${DIRETORIO%/}"; done

registrar "=== reinicia-pims (somente_descobrir=$SOMENTE_DESCOBRIR) diretório=$DIRETORIO ==="

[ -d "$DIRETORIO" ] || { dizer "ERRO: este diretório não existe: $DIRETORIO"; dizer "Nada foi executado."; exit 1; }
DIRETORIO_REAL="$(cd -- "$DIRETORIO" 2>/dev/null && pwd -P)"
[ -n "$DIRETORIO_REAL" ] || { dizer "ERRO: não consegui entrar em: $DIRETORIO"; exit 1; }
case "$DIRETORIO_REAL" in
  /|/tmp|/volume|/etc|/usr|/var|/home|/opt)
    dizer "ERRO: diretório genérico demais: $DIRETORIO_REAL"; dizer "Nada foi executado."; exit 1 ;;
esac

dizer ""
dizer "Diretório de início: $DIRETORIO_REAL"
dizer "Procurando $NOME_SCRIPT (até $PROFUNDIDADE níveis, sem seguir link simbólico)..."

TMP_LISTA="$(mktemp)"; TMP_ERROS="$(mktemp)"; TMP_SAIDA="$(mktemp)"
trap 'rm -f "$TMP_LISTA" "$TMP_ERROS" "$TMP_SAIDA"' EXIT
find -P "$DIRETORIO_REAL" -maxdepth "$PROFUNDIDADE" -type f -name "$NOME_SCRIPT" -print0 \
  2>"$TMP_ERROS" | tr '\0' '\n' | sort >"$TMP_LISTA"

CANDIDATOS=()
while IFS= read -r linha; do [ -n "$linha" ] && CANDIDATOS+=("$linha"); done <"$TMP_LISTA"

[ -s "$TMP_ERROS" ] && { dizer "ATENÇÃO: a procura teve erros (permissão?) e pode estar incompleta:"; head -n 5 "$TMP_ERROS"; }

if [ "${#CANDIDATOS[@]}" -eq 0 ]; then
  dizer ""
  dizer "Não achei o $NOME_SCRIPT a partir de:"
  dizer "  $DIRETORIO_REAL"
  dizer "Confira o começo do diretório (algumas instalações têm nome diferente)."
  dizer "Nada foi executado."
  exit 1
fi

dizer ""
dizer "Arquivo encontrado:"
i=1; for c in "${CANDIDATOS[@]}"; do dizer "  $i) $c"; i=$((i+1)); done

if [ "${#CANDIDATOS[@]}" -eq 1 ]; then
  INIT_SCRIPT="${CANDIDATOS[0]}"
else
  printf 'Mais de um encontrado. Digite o número do certo, ou ENTER para cancelar: '
  IFS= read -r escolha || escolha=""
  escolha="$(aparar "$escolha")"
  case "$escolha" in ''|*[!0-9]*) dizer "Cancelado. Nada foi executado."; exit 1 ;; esac
  [ "$escolha" -ge 1 ] && [ "$escolha" -le "${#CANDIDATOS[@]}" ] || { dizer "Cancelado. Nada foi executado."; exit 1; }
  INIT_SCRIPT="${CANDIDATOS[$((escolha-1))]}"
fi

# Processo relacionado: linha de comando contém o diretório desta instalação.
processos() {
  ps -eo pid=,ppid=,etime=,args= 2>/dev/null | awk -v base="$DIRETORIO_REAL" -v eu="$$" '
    $1 == eu { next }
    index($0, "reinicia-pims.sh") { next }
    index($0, base) { print }'
}
mostrar_processos() {
  local p; p="$(processos)"
  if [ -n "$p" ]; then
    dizer "Processo(s) desta instalação (PID PPID TEMPO COMANDO):"
    printf '%s\n' "$p"; printf '%s\n' "$p" >>"$LOG_ARQUIVO" 2>/dev/null || true
  else
    dizer "Nenhum processo com este diretório na linha de comando (pode já estar parado)."
  fi
}

dizer ""
mostrar_processos
dizer ""
dizer "Comandos que serão executados, nesta ordem:"
dizer "  1. bash \"$INIT_SCRIPT\" stop"
dizer "     (esperar o processo sumir, até ${ESPERA_PARAR}s; sem kill forçado)"
dizer "  2. bash \"$INIT_SCRIPT\" start"
dizer "Log deste script: $LOG_ARQUIVO"

if [ "$SOMENTE_DESCOBRIR" -eq 1 ]; then
  dizer ""
  dizer "Modo somente-descobrir: nada foi parado nem subido."
  exit 0
fi

dizer ""
printf 'Para reiniciar agora, digite REINICIAR (qualquer outra coisa cancela): '
IFS= read -r confirmacao || confirmacao=""
[ "$(aparar "$confirmacao")" = "REINICIAR" ] || { dizer "Cancelado. Nada foi executado."; exit 1; }
registrar "Confirmação digitada pelo usuário."

dizer ""
dizer "Parando: bash \"$INIT_SCRIPT\" stop"
if command -v timeout >/dev/null 2>&1; then
  timeout "$ESPERA_PARAR" bash "$INIT_SCRIPT" stop >"$TMP_SAIDA" 2>&1
else
  bash "$INIT_SCRIPT" stop >"$TMP_SAIDA" 2>&1
fi
CODIGO_STOP=$?
[ -s "$TMP_SAIDA" ] && { head -n 50 "$TMP_SAIDA"; head -n 50 "$TMP_SAIDA" >>"$LOG_ARQUIVO" 2>/dev/null || true; }
dizer "Stop terminou com código $CODIGO_STOP."

decorrido=0
while [ -n "$(processos)" ] && [ "$decorrido" -lt "$ESPERA_PARAR" ]; do
  sleep 2; decorrido=$((decorrido+2)); printf '.'
done
[ "$decorrido" -gt 0 ] && echo ""
if [ -n "$(processos)" ]; then
  dizer "ERRO: o processo ainda está no ar depois de ${ESPERA_PARAR}s."
  mostrar_processos
  dizer "Não usei kill forçado e NÃO subi outro processo. Verifique manualmente."
  exit 1
fi
dizer "Processo parado."

dizer ""
dizer "Subindo: bash \"$INIT_SCRIPT\" start"
bash "$INIT_SCRIPT" start >"$TMP_SAIDA" 2>&1
CODIGO_START=$?
[ -s "$TMP_SAIDA" ] && { head -n 50 "$TMP_SAIDA"; head -n 50 "$TMP_SAIDA" >>"$LOG_ARQUIVO" 2>/dev/null || true; }
dizer "Start terminou com código $CODIGO_START."
[ "$CODIGO_START" -eq 0 ] || { dizer "ERRO no start. Veja o log: $LOG_ARQUIVO"; mostrar_processos; exit 1; }

decorrido=0
while [ -z "$(processos)" ] && [ "$decorrido" -lt "$ESPERA_SUBIR" ]; do
  sleep 2; decorrido=$((decorrido+2)); printf '.'
done
[ "$decorrido" -gt 0 ] && echo ""

dizer ""
dizer "Log(s) recente(s) da instalação:"
LISTA_LOGS="$(find -P "$DIRETORIO_REAL" -maxdepth "$PROFUNDIDADE" -type f -name '*.log' -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n 2)"
if [ -n "$LISTA_LOGS" ]; then
  printf '%s\n' "$LISTA_LOGS" | while IFS=' ' read -r _ arquivo; do
    [ -n "$arquivo" ] || continue
    echo "  --- $arquivo"; tail -n 20 -- "$arquivo" 2>/dev/null || echo "  (não consegui ler)"
  done
else
  dizer "  Não achei arquivo .log até $PROFUNDIDADE níveis."
fi

if [ -n "$(processos)" ]; then
  dizer ""
  dizer "Confirmado: processo no ar."
  mostrar_processos
  dizer "Pronto: ambiente reiniciado. Log completo: $LOG_ARQUIVO"
  registrar "SUCESSO: processo confirmado no ar."
  exit 0
else
  dizer ""
  dizer "ATENÇÃO: start executado, mas não confirmei processo no ar em ${ESPERA_SUBIR}s."
  dizer "Pode demorar mais ou rodar com outro nome. Confira manualmente: $LOG_ARQUIVO"
  exit 2
fi
