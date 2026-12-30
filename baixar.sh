#!/usr/bin/env bash
# baixar.sh — cria a pasta automacoesagro e baixa dentro dela:
#   atualiza-multicultivo.sh   (atualizacao do Multicultivo)
#   atualiza-certificado.sh    (certificado do PIMS Connector, unico/facil)
#   reinicia-pims.sh           (reinicia o PIMS)
#
# Uso (comando unico):
#   curl -fLO https://raw.githubusercontent.com/CarllosCabrall/automacoes-totvs/main/baixar.sh && bash baixar.sh
#
# Se a pasta automacoesagro ja existir, os scripts dentro dela sao
# atualizados e nenhum outro arquivo e apagado.
# Sem senha e sem dado de cliente: so baixa os scripts publicos.
set -u

BASE="https://raw.githubusercontent.com/CarllosCabrall/automacoes-totvs/main"
PASTA="automacoesagro"
ARQUIVOS=(atualiza-multicultivo.sh atualiza-certificado.sh reinicia-pims.sh)

if ! mkdir -p "$PASTA"; then
  echo "ERRO: nao foi possivel criar/usar a pasta '$PASTA' aqui: $(pwd)" >&2
  echo "Confira se ja existe um arquivo com esse nome e se voce tem permissao de escrita." >&2
  exit 1
fi

baixar_um() {
  local arquivo="$1"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL -o "$PASTA/$arquivo" "$BASE/$arquivo"
  elif command -v wget >/dev/null 2>&1; then
    wget -O "$PASTA/$arquivo" "$BASE/$arquivo"
  else
    echo "ERRO: nao encontrei curl nem wget neste servidor. Instale um dos dois e rode de novo." >&2
    return 1
  fi
}

falhas=()
for arquivo in "${ARQUIVOS[@]}"; do
  echo "Baixando $PASTA/$arquivo ..."
  if baixar_um "$arquivo" && [ -s "$PASTA/$arquivo" ]; then
    chmod +x "$PASTA/$arquivo"
    echo "  OK: $PASTA/$arquivo"
  else
    echo "  ERRO ao baixar $arquivo" >&2
    falhas+=("$arquivo")
  fi
done

if [ "${#falhas[@]}" -gt 0 ]; then
  echo "" >&2
  echo "ERRO: nao foi possivel baixar: ${falhas[*]}" >&2
  echo "Confira a internet do servidor e se os arquivos ja foram publicados em:" >&2
  echo "  $BASE/" >&2
  echo "Depois rode 'bash baixar.sh' de novo. Os demais arquivos da pasta nao foram apagados." >&2
  exit 1
fi

chmod +x baixar.sh 2>/dev/null || true
echo ""
echo "Pronto! Scripts em: $(pwd)/$PASTA"
echo "  bash automacoesagro/atualiza-multicultivo.sh \"<link>\""
echo "  bash automacoesagro/atualiza-certificado.sh"
echo "  bash automacoesagro/reinicia-pims.sh"
