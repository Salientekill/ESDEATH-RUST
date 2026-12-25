#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PID_FILE="$SCRIPT_DIR/.bot.pid"
# Um binário por arquitetura, os dois em esdeath/ (o start.sh escolhe a cada
# partida, e a pasta pode mudar de servidor). Instala os dois; o desta máquina
# é o que confere a assinatura e é guardado para voltar de versão.
case "$(uname -m)" in
    aarch64 | arm64) NOME_BIN="esdeath-bot-aarch64"; ALVO_DEV="aarch64-unknown-linux-musl" ;;
    *) NOME_BIN="esdeath-bot"; ALVO_DEV="x86_64-unknown-linux-musl" ;;
esac
OUTRO_BIN="esdeath-bot"
[ "$NOME_BIN" = "esdeath-bot" ] && OUTRO_BIN="esdeath-bot-aarch64"
BIN="$SCRIPT_DIR/esdeath/$NOME_BIN"
DEV_BIN="$SCRIPT_DIR/target/$ALVO_DEV/release/esdeath-bot"

# Manifesto assinado da release (esdeath/manifesto + .sig): versão e sha256 de
# TUDO o que veio no clone. Quem confere é o binário que está rodando AGORA: a
# chave pública mora nele, e nada do clone merece confiança ainda.
#
# A decisão de conferir vem do `.version` instalado, não de executar o binário:
# a partir da 3.31 qualquer falha (binário ausente, flag desconhecida, timeout)
# CANCELA a atualização. Abaixo da 3.31 o binário não conhece --verificar e,
# pior, trata flag desconhecida subindo o bot — então nem é chamado.
VERSAO_COM_VERIFICADOR="3.31"
versao_de() {
    printf '%s' "${1:-}" | tr -d '[:space:]' | sed 's/^v//' | grep -oE '^[0-9]+\.[0-9]+' || true
}
versao_instalada() { versao_de "${CURRENT:-}"; }
instalada_confere() {
    local v
    v=$(versao_instalada)
    [ -n "$v" ] && [ "$(printf '%s\n%s\n' "$VERSAO_COM_VERIFICADOR" "$v" | sort -V | head -1)" = "$VERSAO_COM_VERIFICADOR" ]
}
conferir_assinatura() {
    local pasta="$1" t=""
    # `.version` ausente/ilegível não prova que a instalada é antiga: seguir sem
    # conferir abriria a troca sem assinatura para qualquer instalação mexida.
    if [ -z "$(versao_instalada)" ]; then
        echo "ERRO: não deu para ler a versão instalada (${CURRENT:-?}) — atualização cancelada, nada foi trocado. Para reinstalar: apague esdeath/$NOME_BIN e rode bash setup.sh."
        return 1
    fi
    if ! instalada_confere; then
        echo "AVISO: a versão instalada (${CURRENT:-?}) não confere assinatura; seguindo sem conferir."
        return 0
    fi
    command -v timeout >/dev/null 2>&1 && t="timeout 120"
    if (cd "$SCRIPT_DIR" && $t "$BIN" --verificar "$pasta" "$CURRENT"); then
        return 0
    fi
    echo "ERRO: a versão baixada não passou na conferência da assinatura — atualização cancelada, nada foi trocado."
    return 1
}

# Sem versão pedida vem a mais nova publicada, e a API recusa versão grande
# acima da que a chave libera: o bot ficaria parado. $1 = versão baixada.
barrar_versao_grande() {
    local nova atual ultima
    nova=$(versao_de "$1"); nova="${nova%%.*}"
    atual=$(versao_instalada); atual="${atual%%.*}"
    if [ -z "$nova" ] || [ -z "$atual" ] || [ "$nova" -le "$atual" ]; then return 0; fi
    # O bot repassa ao dono só a linha do ERRO.
    echo "ERRO: a versão nova é a $1, e a chave precisa liberar a versão $nova; nada foi trocado. Se já libera: bash atualizar.sh $1"
    ultima=$(sed -n "s/.*\"$atual\":\"\([^\"]*\)\".*/\1/p" "$TMPDIR/pub/versions.json" 2>/dev/null | head -1)
    if [ -n "$ultima" ] && [ "${ultima#v}" != "${CURRENT#v}" ]; then
        echo "Para ficar na versão $atual, com as últimas correções: bash atualizar.sh $ultima"
    fi
    echo "Na dúvida, mande atualizarbot no privado do bot: ele confere a chave e instala a mais nova que ela libera."
    return 1
}

# A versão nova fica "em teste" até o bot passar 3 min de pé (ele apaga a
# marca); se cair 3 vezes antes disso, o start.sh volta para `de`. Marca velha
# de outra troca sai sempre. Reinstalar a versão que está em teste recomeça a
# contagem e mantém o `de`: sem a marca, o rollback automático deixava de agir.
# Fora do teste, reinstalar não marca nada (acusaria a versão que está rodando).
marcar_em_teste() {
    local marca="$SCRIPT_DIR/.backups/em_teste" de="$CURRENT"
    if [ "$CURRENT" = "$NEW" ] && [ "$(sed -n 's/^para=//p' "$marca" 2>/dev/null | head -1)" = "$NEW" ]; then
        de=$(sed -n 's/^de=//p' "$marca" | head -1)
    fi
    # Recado de rollback de outra troca: o binário que o consumiria pode nem existir mais.
    rm -f "$marca" "$SCRIPT_DIR/.backups/rollback_feito"
    [ "$de" != "$NEW" ] || return 0
    [ -f "$SCRIPT_DIR/.backups/$NOME_BIN.$de" ] || return 0
    printf 'de=%s\npara=%s\nquedas=0\n' "$de" "$NEW" > "$marca"
}

# Script novo entra por rename: o bash lê o script aos pedaços, e `cp` por cima
# faria este atualizar.sh (e o start.sh do supervisor) seguir no arquivo NOVO a
# partir do byte em que estava.
instalar_script() {
    [ -f "$1" ] || return 1
    cp "$1" "$2.new.$$" && chmod +x "$2.new.$$" && mv "$2.new.$$" "$2"
}

# Troca por rename: `cp` por cima do binário em uso dá "Text file busy" em
# alguns ambientes (containers). $2 = destino (padrão: o desta máquina).
trocar_binario() {
    local destino="${2:-$BIN}"
    cp "$1" "$destino.new.$$" && chmod +x "$destino.new.$$" && mv -f "$destino.new.$$" "$destino" && return 0
    rm -f "$destino.new.$$"
    return 1
}

# Na pasta do bot, não no /tmp: em painel (Pterodactyl) o /tmp do container
# é pequeno ou fora da cota, e o clone do repo público estoura (os error 28).
# Aspas no trap: com espaço no caminho, `rm -rf $TMPDIR` apagaria OUTRA pasta.
criar_temporario() {
    # Sobra de atualização morta no meio (kill -9 não roda o trap): ~30 MB cada.
    find "$SCRIPT_DIR" -maxdepth 1 -name '.atualizar.??????' -type d -mmin +60 \
        -exec rm -rf -- {} + 2>/dev/null || true
    TMPDIR=$(mktemp -d "$SCRIPT_DIR/.atualizar.XXXXXX") || return 1
    trap 'rm -rf -- "$TMPDIR"' EXIT
}

# Uma atualização por vez: o bot (!atualizarbot, painel, automática) e alguém
# no terminal trocariam binário e .version ao mesmo tempo. Sem `flock` (imagem
# mínima) segue sem trava, como antes.
pegar_trava() {
    command -v flock >/dev/null 2>&1 || return 0
    exec 9>"$SCRIPT_DIR/.atualizar.trava"
    flock -n 9 && return 0
    echo "ERRO: já há uma atualização em andamento; tente de novo em alguns minutos."
    return 1
}

# Em painel (Bronxys etc.) o .bot.pid sobrevive ao reinício do container com
# PID morto ou reciclado por outro processo; o próximo start.sh mataria esse.
limpar_pid_velho() {
    [ -f "$PID_FILE" ] || return 0
    local pid cmd
    pid=$(cat "$PID_FILE" 2>/dev/null || echo "")
    if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
        echo "Limpando .bot.pid stale (PID $pid nao existe)."
        rm -f "$PID_FILE"
        return 0
    fi
    cmd=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)
    if ! echo "$cmd" | grep -qE "esdeath-bot|start\.sh"; then
        echo "Limpando .bot.pid stale (PID $pid nao e do bot: $cmd)."
        rm -f "$PID_FILE"
    fi
}

# Dados JSON: soma o que falta, sem tocar no que o cliente editou.
#
# Antes, o arquivo era copiado só quando NÃO existia — o que preserva as
# edições dele, mas congela as nossas: quem já tinha rodado o bot uma vez nunca
# mais recebia brincadeira, frase ou resposta nova. O merge é aditivo e roda no
# binário, que sabe ler JSON: chave nova entra, chave existente fica com o
# valor do cliente. `mesclar_dados` cai no comportamento antigo se o binário
# for velho demais pra conhecer a flag.
mesclar_dados() {
    # Mídia: só entra o que falta — o cliente pode ter trocado um áudio ou uma
    # figurinha pelo dele, e o arquivo não tem como ser mesclado.
    for d in audios figs; do
        [ -d "$TMPDIR/pub/dados/midias/$d" ] || continue
        mkdir -p "$SCRIPT_DIR/dados/midias/$d"
        for f in "$TMPDIR/pub/dados/midias/$d/"*; do
            [ -e "$f" ] || continue
            dest="$SCRIPT_DIR/dados/midias/$d/$(basename "$f")"
            [ -e "$dest" ] || cp "$f" "$dest" || echo "   ! mídia $(basename "$f")"
        done
    done
    [ -d "$TMPDIR/pub/dados/org/json" ] || return 0
    mkdir -p "$SCRIPT_DIR/dados/org/json"
    # Jogos do !jogos: SOBRESCREVE os nossos, preserva os do cliente.
    #
    # Antes era add-only e isso congelava o catálogo: quem já tinha os arquivos
    # nunca recebia jogo corrigido — a mesma armadilha que o merge de configs
    # abaixo resolve, reintroduzida aqui. Como o cliente não edita jogo, o certo
    # é copiar por cima.
    #
    # Para saber o que é nosso sem manifesto, usamos a marca "HIURA" que o motor
    # escreve no cabeçalho de todo jogo que geramos. Arquivo com a marca e fora
    # do catálogo novo é jogo nosso aposentado -> some. Arquivo sem a marca é do
    # cliente -> fica. NÃO remover essa marca do motor.
    if [ -d "$TMPDIR/pub/dados/org/json/jogos" ]; then
        mkdir -p "$SCRIPT_DIR/dados/org/json/jogos"
        for f in "$SCRIPT_DIR/dados/org/json/jogos/"*.json; do
            [ -e "$f" ] || continue
            nome="$(basename "$f")"
            if [ ! -e "$TMPDIR/pub/dados/org/json/jogos/$nome" ]; then
                # `if` e não `&&`: sob `set -e` uma lista AND que termina em
                # falso derruba o script inteiro.
                if grep -q "HIURA" "$f" 2>/dev/null; then
                    rm -f "$f"
                    echo "   - jogo aposentado: $nome"
                fi
            fi
        done
        for f in "$TMPDIR/pub/dados/org/json/jogos/"*.json; do
            [ -e "$f" ] || continue
            cp -f "$f" "$SCRIPT_DIR/dados/org/json/jogos/" || echo "   ! jogo $(basename "$f")"
        done
    fi
    # `timeout` porque binário anterior à flag NÃO falha com um argumento que
    # não conhece — ele ignora e sobe o bot. Na distribuição normal script e
    # binário chegam juntos e isso não acontece, mas o custo do cinto é uma
    # linha e o de errar é uma atualização que nunca termina.
    _t=""
    command -v timeout >/dev/null 2>&1 && _t="timeout 120"
    if (cd "$SCRIPT_DIR" && $_t "$BIN" --mesclar-dados "$TMPDIR/pub/dados/org/json"); then
        return 0
    fi
    echo "   (merge indisponível: copiando só os arquivos ausentes)"
    for f in "$TMPDIR/pub/dados/org/json/"*.json; do
        [ -e "$f" ] || continue
        dest="$SCRIPT_DIR/dados/org/json/$(basename "$f")"
        [ -f "$dest" ] || cp "$f" "$dest" || echo "   ! não deu pra copiar $(basename "$f")"
    done
    # Dado é best-effort: quando esta função roda, o binário novo JÁ está no
    # lugar e o `.version` ainda não foi gravado. Sob `set -e`, um `cp` que
    # falhasse abortaria aqui e deixaria o cliente com binário novo e versão
    # antiga registrada — pior que ficar sem uma brincadeira.
    return 0
}
# Download, conferência, backup e troca — o caminho único dos modos `auto` e
# `update` (eram duas cópias, e a correção do temporário entrou só numa).
instalar_versao() {
    local baixada="" copia="" f
    limpar_pid_velho
    criar_temporario || { echo "ERRO: não consegui criar a pasta temporária em $SCRIPT_DIR."; return 1; }
    echo "Baixando atualizacao${TARGET_TAG:+ (tag $TARGET_TAG)}..."
    local ramo=()
    [ -n "$TARGET_TAG" ] && ramo=(--branch "$TARGET_TAG")
    git clone --depth 1 ${ramo[@]+"${ramo[@]}"} "$PUBLIC_REPO" "$TMPDIR/pub" --quiet \
        || { echo "ERRO: falha ao baixar${TARGET_TAG:+ a tag $TARGET_TAG} (git instalado e rede ok?)."; return 1; }
    if [ ! -f "$TMPDIR/pub/esdeath/$NOME_BIN" ]; then
        echo "ERRO: a versão baixada não tem o bot para esta máquina ($(uname -m)); nada foi trocado."
        return 1
    fi
    [ -f "$TMPDIR/pub/.version" ] && baixada=$(tr -d '[:space:]' < "$TMPDIR/pub/.version")
    # Não instalar binário cuja versão não corresponde à tag solicitada.
    if [ -z "$TARGET_TAG" ]; then
        barrar_versao_grande "$baixada" || return 1
    else
        if [ -z "$baixada" ]; then
            echo "ERRO: release sem .version; nenhuma troca realizada."
            return 1
        fi
        if [ "$baixada" != "$TARGET_TAG" ] && [ "$baixada" != "${TARGET_TAG#v}" ]; then
            echo "ERRO: solicitada $TARGET_TAG, mas o repositório informa '$baixada'. Nada foi trocado."
            return 1
        fi
    fi
    conferir_assinatura "$TMPDIR/pub" || return 1
    # Só agora, e só trocando de versão: guardar antes de baixar apagava a única
    # cópia da versão anterior quando a atualização falhava ou era da mesma versão.
    if [ -f "$BIN" ] && [ "${baixada#v}" != "$(printf '%s' "${CURRENT#v}" | tr -d '[:space:]')" ]; then
        copia="$SCRIPT_DIR/.backups/$NOME_BIN.$CURRENT"
        mkdir -p "$SCRIPT_DIR/.backups"
        # Explícito: chamada como `instalar_versao || exit`, a função roda sem
        # `set -e`, e trocar sem backup tiraria o caminho de volta.
        cp "$BIN" "$copia" \
            || { rm -f "$copia"; echo "ERRO: não consegui guardar o binário atual (disco cheio?)."; return 1; }
    fi
    trocar_binario "$TMPDIR/pub/esdeath/$NOME_BIN" \
        || { echo "ERRO: não consegui trocar o binário (disco cheio?)."; return 1; }
    # Trocado: fica só a versão que acabou de sair.
    if [ -n "$copia" ]; then
        for f in "$SCRIPT_DIR/.backups/$NOME_BIN".*; do
            [ "$f" = "$copia" ] || rm -f -- "$f"
        done
    fi
    # O da outra arquitetura não roda aqui; vai junto para a pasta poder mudar de servidor.
    if [ -f "$TMPDIR/pub/esdeath/$OUTRO_BIN" ]; then
        trocar_binario "$TMPDIR/pub/esdeath/$OUTRO_BIN" "$SCRIPT_DIR/esdeath/$OUTRO_BIN" \
            || echo "   ! não copiei o $OUTRO_BIN (o bot desta máquina já foi trocado)"
    fi

    # Scripts e template (best-effort)
    instalar_script "$TMPDIR/pub/start.sh" "$SCRIPT_DIR/start.sh" || true
    instalar_script "$TMPDIR/pub/atualizar.sh" "$SCRIPT_DIR/atualizar.sh" || true
    instalar_script "$TMPDIR/pub/setup.sh" "$SCRIPT_DIR/setup.sh" || true
    if [ -f "$TMPDIR/pub/esdeath/bot_config.json.template" ]; then
        cp "$TMPDIR/pub/esdeath/bot_config.json.template" "$SCRIPT_DIR/esdeath/bot_config.json.template" 2>/dev/null || true
    fi

    mesclar_dados

    # Troca de uma vez: disco cheio no meio deixava o arquivo vazio, e o bot sem versão.
    if [ -s "$TMPDIR/pub/.version" ]; then
        cp "$TMPDIR/pub/.version" "$SCRIPT_DIR/.version.novo.$$" \
            && mv -f "$SCRIPT_DIR/.version.novo.$$" "$SCRIPT_DIR/.version" \
            || { rm -f "$SCRIPT_DIR/.version.novo.$$"; echo "   ! não consegui registrar a versão nova"; }
    fi
    NEW=$(cat "$SCRIPT_DIR/.version" 2>/dev/null || echo "desconhecida")
    marcar_em_teste
    echo "Atualizado: $CURRENT -> $NEW"
}

# A versão abandonada vira "ruim": sem isso a atualização automática a
# reinstalava na hora seguinte (o rollback automático do start.sh já marcava).
voltar_para() {
    local alvo="$1" backup="$SCRIPT_DIR/.backups/$NOME_BIN.$1"
    local salvaguarda="$SCRIPT_DIR/.backups/.rollback-anterior.$$"
    local versao_tmp="$SCRIPT_DIR/.version.rollback.$$"
    if [ ! -s "$backup" ]; then
        echo "Backup '$alvo' não encontrado ou vazio."
        return 1
    fi
    if [ ! -f "$BIN" ]; then
        echo "ERRO: binário atual ausente; restauração cancelada."
        return 1
    fi
    # Salva o binário anterior para recuperação caso a escrita falhe.
    cp -p "$BIN" "$salvaguarda" || { echo "ERRO: sem espaço para salvaguarda."; return 1; }
    if ! printf '%s\n' "$alvo" > "$versao_tmp"; then
        rm -f "$salvaguarda" "$versao_tmp"
        return 1
    fi
    if ! trocar_binario "$backup"; then
        rm -f "$salvaguarda" "$versao_tmp"
        echo "ERRO: falha ao instalar backup; versão anterior preservada."
        return 1
    fi
    if ! mv -f "$versao_tmp" "$SCRIPT_DIR/.version"; then
        echo "ERRO: falha ao registrar versão; tentando restaurar binário anterior."
        trocar_binario "$salvaguarda" || echo "CRÍTICO: restaure manualmente $salvaguarda"
        rm -f "$versao_tmp"
        return 1
    fi
    # Mantém uma cópia recuperável da versão anterior caso a restaurada não inicie.
    if [ "$CURRENT" != "nenhuma" ] && [ "$CURRENT" != "$alvo" ]; then
        mv -f "$salvaguarda" "$SCRIPT_DIR/.backups/$NOME_BIN.$CURRENT" || true
    else
        rm -f "$salvaguarda"
    fi
    rm -f "$SCRIPT_DIR/.backups/em_teste"
    if [ "$CURRENT" != "$alvo" ] && [ "$CURRENT" != "nenhuma" ] \
        && ! grep -qxF "$CURRENT" "$SCRIPT_DIR/.backups/ruins" 2>/dev/null; then
        echo "$CURRENT" >> "$SCRIPT_DIR/.backups/ruins" || echo "AVISO: não foi possível marcar versão anterior como ruim."
    fi
    echo "Binário e .version restaurados para $alvo."
    echo "Se o bot falhar ao iniciar, execute novamente rollback e selecione $CURRENT."
}

# Os testes (tests/scripts/atualizacao.sh) carregam só as funções acima.
if [ "${ESDEATH_SO_FUNCOES:-0}" = "1" ]; then
    return 0 2>/dev/null || exit 0
fi

PUBLIC_REPO="https://github.com/Salientekill/ESDEATH-RUST.git"
MODE="${1:-update}"
# Aceita versão diretamente: v3.55, V3.55 ou 3.55.
if [[ "$MODE" =~ ^[vV]?([0-9]+\.[0-9]+(\.[0-9]+)?)$ ]]; then
    DIRECT_TAG="v${BASH_REMATCH[1]}"
    MODE="update"
else
    DIRECT_TAG=""
fi
# Tag alvo (ex: v1.138) passada pelo gate de versão do bot. Vazio = main (latest).
# Clonar a tag garante que um cliente do major 1 baixe o binário v1.x mesmo
# quando o main já está no v2.x — sem isso ele se brickaria (API rejeita EV2).
# Sem tag, quem segura a troca de major é `barrar_versao_grande`.
TARGET_TAG="${DIRECT_TAG:-${2:-}}"
if [ -n "$TARGET_TAG" ]; then
    if [[ "$TARGET_TAG" =~ ^[vV]?([0-9]+\.[0-9]+(\.[0-9]+)?)$ ]]; then
        TARGET_TAG="v${BASH_REMATCH[1]}"
    else
        echo "ERRO: tag inválida: $TARGET_TAG (exemplo: v3.55)." >&2
        exit 1
    fi
fi

CURRENT=$(cat "$SCRIPT_DIR/.version" 2>/dev/null || echo "nenhuma")
[ -n "$CURRENT" ] || CURRENT="nenhuma"
# Sem `.version` (instalação copiada à mão, arquivo apagado), a versão vem do
# próprio binário: `--version` existe desde muito antes do verificador (3.31),
# e só uma resposta no formato dele vale.
if [ "$CURRENT" = "nenhuma" ] && [ -x "$BIN" ]; then
    _t=""; command -v timeout >/dev/null 2>&1 && _t="timeout 10"
    _v=$($_t "$BIN" --version 2>/dev/null | sed -n 's/^ESDEATH BOT v\([0-9][0-9.]*\)$/\1/p' | head -1)
    if [ -n "$_v" ]; then
        CURRENT="v$_v"
        printf '%s\n' "$CURRENT" > "$SCRIPT_DIR/.version"
        echo "Versão lida do binário: $CURRENT (.version recriado)"
    fi
fi

# Função: para o bot se estiver rodando (mata supervisor start.sh também)
stop_bot() {
    if [ -f "$PID_FILE" ]; then
        OLD_PID=$(cat "$PID_FILE")
        if kill -0 "$OLD_PID" 2>/dev/null; then
            echo "Parando bot (PID $OLD_PID)..."
            kill "$OLD_PID" 2>/dev/null || true
            sleep 3
            kill -9 "$OLD_PID" 2>/dev/null || true
        fi
        rm -f "$PID_FILE"
    fi
}

# Função: mata só os processos do binário do bot, preservando o supervisor.
# Usado no modo 'auto' (chamado de dentro do próprio bot) para que o
# start.sh detecte a saída e relance automaticamente com a nova versão.
# pgrep/pkill -f tratam o argumento como regex: o caminho vai escapado (pasta com
# `.`, `+` ou `(` casaria com processo alheio).
re_escape() { printf '%s' "$1" | sed 's/[][\.*^$+?(){}|]/\\&/g'; }

stop_bot_bin_only() {
    for BIN_PATTERN in "$BIN" "$DEV_BIN"; do
        BIN_PATTERN=$(re_escape "$BIN_PATTERN")
        if pgrep -f "$BIN_PATTERN" >/dev/null 2>&1; then
            echo "Matando binário do bot ($BIN_PATTERN)..."
            pkill -TERM -f "$BIN_PATTERN" 2>/dev/null || true
        fi
    done
}

# ═══════════════════════════════════════════════════════════
# Modo AUTO — invocado pelo próprio bot (comando !atualizarbot).
# Não toca no PID do supervisor: baixa nova versão, troca o
# binário, mata só o processo atual do bot. O start.sh detecta
# o exit e relança automaticamente com a nova versão.
# ═══════════════════════════════════════════════════════════
if [ "$MODE" = "auto" ]; then
    echo "=== ESDEATH BOT — Atualizacao automatica ==="
    echo "Versao atual: $CURRENT"
    pegar_trava || exit 1
    instalar_versao || exit 1

    # Mata só o binário do bot (supervisor continua vivo e relança).
    # Delay pra dar tempo da mensagem ser enviada antes do kill.
    # Sem herdar o stdout: o bot lê a saída deste script até o EOF, e com o
    # subshell segurando o pipe ele só voltaria depois do próprio SIGTERM.
    (sleep 2 && stop_bot_bin_only) >/dev/null 2>&1 9>&- &
    exit 0
fi

# ═══════════════════════════════════════════════════════════
# Modo ROLLBACK
# ═══════════════════════════════════════════════════════════
if [ "$MODE" = "rollback" ]; then
    echo "=== ESDEATH BOT — Rollback ==="
    echo "Versão atual: $CURRENT"
    echo ""

    BACKUP_DIR="$SCRIPT_DIR/.backups"
    if [ ! -d "$BACKUP_DIR" ] || [ -z "$(ls -A "$BACKUP_DIR" 2>/dev/null)" ]; then
        echo "Nenhum backup encontrado."
        exit 1
    fi

    echo "Backups disponíveis:"
    ls -t "$BACKUP_DIR"/"$NOME_BIN".* 2>/dev/null | while read -r f; do
        echo "  - ${f##*/"$NOME_BIN".}"
    done
    echo ""

    # Repete a pergunta em caso de versão inexistente, sem derrubar o servidor.
    while true; do
        if ! read -r -p "Qual versão restaurar? (ex: v3.54, V3.54 ou 3.54): " TARGET; then
            echo "Entrada encerrada; rollback cancelado."
            exit 1
        fi
        TARGET="$(printf '%s' "$TARGET" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        [ -n "$TARGET" ] || { echo "Cancelado."; exit 0; }
        case "$TARGET" in
            [vV]*) TARGET="v${TARGET:1}" ;;
            [0-9]*) TARGET="v$TARGET" ;;
        esac
        if [ -f "$BACKUP_DIR/$NOME_BIN.${TARGET}" ]; then
            break
        fi
        echo "Backup '$TARGET' não encontrado. Nenhuma alteração foi feita."
        echo "Versões disponíveis:"
        for f in "$BACKUP_DIR"/"$NOME_BIN".*; do
            [ -f "$f" ] || continue
            echo "  - ${f##*/"$NOME_BIN".}"
        done
    done

    echo ""
    if ! read -r -p "Confirma rollback de $CURRENT → $TARGET? [s/N]: " CONFIRM; then
        echo "Entrada encerrada; rollback cancelado."
        exit 1
    fi
    CONFIRM="$(printf '%s' "$CONFIRM" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
    if [ "$CONFIRM" != "s" ]; then
        echo "Cancelado."
        exit 0
    fi

    pegar_trava || exit 1
    # No Pterodactyl, .bot.pid pode apontar para o supervisor start.sh.
    # Nunca encerrar o supervisor durante o rollback: isso derruba o container
    # antes que a restauração termine. Primeiro troca o binário por rename;
    # depois encerra apenas o processo do bot para o supervisor relançá-lo.
    voltar_para "$TARGET" || exit 1

    if pgrep -f "$(re_escape "$BIN")" >/dev/null 2>&1 \
       || pgrep -f "$(re_escape "$DEV_BIN")" >/dev/null 2>&1; then
        echo "Reiniciando apenas o bot (mantendo o supervisor ativo)..."
        stop_bot_bin_only
    else
        echo "Bot não estava rodando; inicie-o pelo botão Ligar do painel."
    fi

    echo ""
    echo "Rollback para $TARGET concluído!"
    if [ "$CURRENT" != "$TARGET" ] && [ "$CURRENT" != "nenhuma" ]; then
        echo "A atualização automática não vai reinstalar a $CURRENT."
        echo "Para voltar a ela: atualizarbot force no privado do bot."
    fi
    echo "Se o servidor estiver desligado, use Ligar no painel (ou bash start.sh fora do painel)."
    exit 0
fi

# ═══════════════════════════════════════════════════════════
# Modo UPDATE (padrão)
#
# NÃO mata o supervisor (start.sh) — em containers (Pterodactyl)
# o PID_FILE contém o PID do start.sh, e matá-lo derruba o
# servidor inteiro antes do download terminar. Estratégia:
# 1) baixa tudo no tmp; 2) só então troca binário e mata o
# binário em execução; 3) supervisor (se houver) relança
# automaticamente com a versão nova.
# ═══════════════════════════════════════════════════════════
echo "=== ESDEATH BOT — Atualizador ==="
echo "Versão atual: $CURRENT"
pegar_trava || exit 1
instalar_versao || exit 1
echo ""

# Reinicia: mata só o binário (preserva start.sh para relançar).
if pgrep -f "$(re_escape "$BIN")" >/dev/null 2>&1 \
   || pgrep -f "$(re_escape "$DEV_BIN")" >/dev/null 2>&1; then
    echo "Reiniciando bot (supervisor relança)..."
    stop_bot_bin_only
else
    echo "Bot nao estava rodando. Execute: bash start.sh"
fi

echo ""
echo "Para rollback: bash atualizar.sh rollback"
