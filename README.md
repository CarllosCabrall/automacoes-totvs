# Automações TOTVS — Multicultivo + certificado PIMS

Pacote único com os dois scripts de trabalho: atualização do Multicultivo
e atualização do certificado do PIMS Connector.

## Baixar (comando único)

Cole no servidor, na pasta onde quer os scripts:

```bash
curl -fLO https://raw.githubusercontent.com/CarllosCabrall/automacoes-totvs/main/baixar.sh && bash baixar.sh
```

Isso baixa `atualiza-multicultivo.sh`, `atualiza-certificado.sh` e
`importa-certificado-pims.sh` para a pasta atual e já deixa tudo executável.

## Uso

**Multicultivo** — primeiro confira sem alterar nada (dry-run), depois execute:

```bash
bash atualiza-multicultivo.sh <link-do-instalador>
bash atualiza-multicultivo.sh --executar <link-do-instalador>
```

O link do instalador é o da atualização da vez, informado por você na hora
— ele não fica fixo no script.

**Certificado PIMS** — fluxo interativo, ele pergunta cliente e URL:

```bash
bash atualiza-certificado.sh
```

(Se pedir permissão, rode com `sudo`.) O `importa-certificado-pims.sh` é o
núcleo que esse script chama — os dois precisam ficar na mesma pasta.
Ajuda completa: `bash atualiza-certificado.sh --help`.

## Proteções

- Backup antes de parar qualquer serviço.
- ZIP do instalador baixado e validado **antes** do downtime.
- Nunca `rm -rf`: remoção é feita movendo para backup, reversível.
- Confirmação antes do passo destrutivo.
- Log de tudo o que foi feito.
- Nenhuma senha e nenhum dado de cliente nos scripts.
