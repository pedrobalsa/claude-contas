# Claude Contas

Um ícone na bandeja do Windows para quem alterna entre mais de uma conta no **app Claude para desktop** (aba Code).

![Painel do Claude Contas](docs/painel.png)

> Projeto pessoal e **não oficial**, sem nenhuma ligação com a Anthropic. Ele depende de arquivos internos do app Claude, que não têm documentação, e pode parar de funcionar depois de uma atualização do app.

## O que ele faz

- **Leva as conversas do Code para as outras contas.** O app guarda a lista de conversas do Code separada por conta, mas as conversas em si ficam numa pasta só do PC. A cada minuto, o Claude Contas copia a lista da conta em uso para as outras contas. Quando você sai e entra com outra conta, as conversas já estão lá e continuam de onde pararam.
- **Mostra o consumo de cada conta**: a semana com todos os modelos, a semana por modelo e as 5 horas, quando o seu plano tiver esse limite. Mostra também quando cada limite zera. O anel do ícone acompanha a semana da conta em uso e fica vermelho a partir de 90%.
- **Prepara a troca**: o botão "Preparar troca de conta" copia tudo na hora. Depois é só clicar em *Sair* no app e entrar com a outra conta.

Ele **não** faz login no app nem mexe nas credenciais do app. A troca de conta continua sendo feita por você no app.

## Requisitos

- Windows 10 ou 11, com o Windows PowerShell 5.1, que já vem no sistema.
- App Claude para desktop com pelo menos uma conversa na aba Code em cada conta.
- Testado no app da Microsoft Store (versão 19.x). Na versão do instalador `.exe`, os caminhos foram previstos, mas ainda não foram testados.

## Instalar

No PowerShell:

```powershell
irm https://raw.githubusercontent.com/pedrobalsa/claude-contas/main/instalar.ps1 | iex
```

Outra opção: baixe o ZIP do repositório, extraia, clique com o botão direito em `instalar.ps1` e escolha **Executar com o PowerShell**.

O instalador:
- copia os arquivos para `%LOCALAPPDATA%\ClaudeContas`;
- cria o atalho "Claude Contas" no menu Iniciar e outro para abrir junto com o Windows. Se não quiser o segundo, use `-SemIniciarComWindows`;
- abre o ícone na bandeja.

O ícone pode aparecer dentro do **^**, perto do relógio. Arraste-o para a barra para deixá-lo sempre visível.

## Usar

1. **Na primeira vez, entre em cada conta no app e crie pelo menos uma conversa na aba Code.** A conta só aparece no painel depois que tiver alguma conversa do Code.
2. **Consumo ao vivo (opcional).** Clique em **Conectar** no cartão de cada conta e entre com aquela conta no navegador. Se a página mostrar um código, cole no campo do cartão. Esse login é só para ler o consumo: ele fica na pasta do Claude Contas, usa o Claude Code que já vem dentro do app e se renova sozinho. Sem conectar, o painel mostra o último valor que o app anotou.
3. **Para trocar de conta:** clique em **Preparar troca de conta**, depois em *Sair* no app, e entre com a outra conta no navegador.

Para dar nome a uma conta, clique no nome dela. No **⋯** ficam as opções de iniciar com o Windows, abrir a pasta de cópias e backups, desconectar o consumo e fechar.

## Segurança dos seus dados

- **Só acrescenta e atualiza.** Ele nunca apaga conversas. Antes de substituir um arquivo, guarda uma cópia em `backups\`, e anota cada cópia em `copias.log`.
- **Só copia arquivos parados.** Arquivos que o app gravou nos últimos 15 segundos ficam para a rodada seguinte.
- **Os logins de consumo ficam no seu PC**, em `perfis\`, dentro da pasta do Claude Contas. Eles só são usados para ler o consumo nos servidores da Anthropic. Para apagar, use "Desconectar consumo" ou apague a pasta.
- **Os ícones** usados pelo programa são lidos do app Claude instalado no seu PC, e não são distribuídos por este repositório. A imagem acima é só uma captura de tela, com contas fictícias.

Use com as contas e os planos de acordo com os termos de uso do Claude.

## Verificar sem instalar

Para ver o que ele copiaria, sem gravar nada:

```powershell
powershell -ExecutionPolicy Bypass -File .\ClaudeAccountsTray.ps1 -Check
```

## Desinstalar

```powershell
powershell -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\ClaudeContas\instalar.ps1" -Remover
```

Isso remove os atalhos e fecha o ícone. Os dados continuam em `%LOCALAPPDATA%\ClaudeContas`; apague a pasta se não quiser mais.

## Licença

MIT
