#!/usr/bin/env bash
# baixar.sh — baixa as automacoes TOTVS para a pasta atual:
#   atualiza-multicultivo.sh      (atualizacao do Multicultivo)
#   atualiza-certificado.sh       (certificado do PIMS Connector, interativo)
#   importa-certificado-pims.sh   (nucleo usado pelo atualiza-certificado.sh)
#
# Uso (comando unico):
#   curl -fLO https://raw.githubusercontent.com/CarllosCabrall/automacoes-totvs/main/baixar.sh && bash baixar.sh
#
# Sem senha e sem dado de cliente: so baixa os scripts publicos.
set -u

BASE="https://raw.githubusercontent.com/CarllosCabrall/automacoes-totvs/main"
ARQUIVOS=(atualiza-multicultivo.sh atualiza-certificado.sh importa-certificado-pims.sh)

baixar_um() {
  local arquivo="$1"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSLO "$BASE/$arquivo"
  elif command -v wget >/dev/null 2>&1; then
    wget -O "$arquivo" "$BASE/$arquivo"
  else
    echo "ERRO: nao encontrei curl nem wget neste servidor. Instale um dos dois e rode de novo." >&2
    return 1
  fi
}

falhas=()
for arquivo in "${ARQUIVOS[@]}"; do
  echo "Baixando $arquivo ..."
  if baixar_um "$arquivo" && [ -s "$arquivo" ]; then
    chmod +x "$arquivo"
    echo "  OK: $arquivo"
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
  echo "Depois rode 'bash baixar.sh' de novo." >&2
  exit 1
fi

chmod +x baixar.sh 2>/dev/null || true
echo ""
echo "Pronto! Scripts na pasta atual: $(pwd)"
echo "  Multicultivo (conferir sem alterar): bash atualiza-multicultivo.sh <link-do-instalador>"
echo "  Multicultivo (atualizar de verdade): bash atualiza-multicultivo.sh --executar <link-do-instalador>"
echo "  Certificado PIMS:                    bash atualiza-certificado.sh"
