# Automações TOTVS Agro

## Baixar (comando único)

Cole no servidor:

```bash
curl -fLO https://raw.githubusercontent.com/CarllosCabrall/automacoes-totvs/main/baixar.sh && bash baixar.sh
```

Isso cria a pasta `automacoesagro`, baixa dentro dela
`atualiza-multicultivo.sh`, `atualiza-certificado.sh` e `reinicia-pims.sh`,
e já deixa os três executáveis. Se a pasta já existir, os scripts são
atualizados dentro dela sem apagar outros arquivos.

## Uso

```bash
bash automacoesagro/atualiza-multicultivo.sh "<link>"
bash automacoesagro/atualiza-certificado.sh
bash automacoesagro/reinicia-pims.sh
```

- **Multicultivo:** o `<link>` é o do instalador da atualização da vez,
  informado na hora — não fica fixo no script.
- **Certificado PIMS:** script único e fácil, interativo — ele pergunta
  o que precisa na tela.
- **Reinicia PIMS:** pergunta única no início, com o diretório padrão
  `/volume/TOTVSAgro/totvs_agro_multicultivo`. Ele localiza o
  `wildfly-init-standalone.sh` a partir desse diretório, mostra o caminho,
  pede confirmação digitada, para com `stop`, espera o processo sumir sem
  kill forçado, sobe com `start` e confirma no ar. Para só conferir sem
  reiniciar: `bash automacoesagro/reinicia-pims.sh --somente-descobrir`.

## Proteções

- Backup antes de parar qualquer serviço.
- ZIP do instalador baixado e validado **antes** do downtime.
- Nunca `rm -rf`: remoção é feita movendo para backup, reversível.
- Confirmação antes do passo destrutivo.
- Log de tudo o que foi feito.
- Nenhuma senha e nenhum dado de cliente nos scripts.
