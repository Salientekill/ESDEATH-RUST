#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PUBLIC_REPO="https://github.com/Salientekill/ESDEATH-RUST.git"

# Versão opcional: `bash setup.sh v4.26`. Sem ela vem a mais nova, que pode ser
# uma versão grande que a chave não libera.
VERSAO=""
if [ -n "${1:-}" ]; then
    if [[ "$1" =~ ^[vV]?([0-9]+\.[0-9]+(\.[0-9]+)?)$ ]]; then
        VERSAO="v${BASH_REMATCH[1]}"
    else
        echo "ERRO: versão inválida: $1 (exemplo: bash setup.sh v4.26)." >&2
        exit 1
    fi
fi

echo "========================================"
echo "  ESDEATH BOT — Setup Inicial"
echo "========================================"
echo ""

# ── 0. Verifica dependências do sistema ────────────────────────────────────
echo "[0/5] Verificando dependências do sistema..."
MISSING_REQUIRED=()
MISSING_OPTIONAL=()

# Obrigatórias
for cmd in git curl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        MISSING_REQUIRED+=("$cmd")
    fi
done

# Recomendadas (mídia / stickers / conversor / downloader)
if ! command -v ffmpeg >/dev/null 2>&1; then
    MISSING_OPTIONAL+=("ffmpeg (stickers, conversor, downloader)")
fi

# Opcional (config mais robusta; tem fallback sed)
if ! command -v python3 >/dev/null 2>&1; then
    MISSING_OPTIONAL+=("python3 (config JSON — fallback sed disponível)")
fi

# Um binário por arquitetura, os dois em esdeath/: o start.sh escolhe o desta
# máquina a cada partida, e a pasta pode mudar de servidor.
case "$(uname -m)" in
    x86_64 | amd64) BIN_MAQUINA="esdeath-bot" ;;
    aarch64 | arm64) BIN_MAQUINA="esdeath-bot-aarch64" ;;
    *)
        echo "      ❌ Arquitetura $(uname -m) não suportada (o bot roda em x86_64 e ARM64)."
        exit 1
        ;;
esac

if [ ${#MISSING_REQUIRED[@]} -gt 0 ]; then
    echo "      ❌ Dependências OBRIGATÓRIAS faltando:"
    for dep in "${MISSING_REQUIRED[@]}"; do
        echo "           - $dep"
    done
    echo ""
    echo "      Instale com:"
    echo "         sudo apt update && sudo apt install -y ${MISSING_REQUIRED[*]}"
    exit 1
fi

if [ ${#MISSING_OPTIONAL[@]} -gt 0 ]; then
    echo "      ⚠️  Dependências recomendadas faltando:"
    for dep in "${MISSING_OPTIONAL[@]}"; do
        echo "           - $dep"
    done
    echo ""
    echo "      Instalar (recomendado):"
    echo "         sudo apt update && sudo apt install -y ffmpeg python3"
    echo ""
    read -p "      Continuar mesmo assim? [s/N]: " CONTINUE
    if [ "${CONTINUE,,}" != "s" ]; then
        exit 1
    fi
fi
echo "      OK."
echo ""

# ── 1. Baixa arquivos do repo público se faltarem (ou se pediu uma versão) ──
if [ -n "$VERSAO" ] || [ ! -f "$SCRIPT_DIR/esdeath/$BIN_MAQUINA" ]; then
    echo "[1/5] Baixando arquivos do repo público${VERSAO:+ (versão $VERSAO)}..."
    # Na pasta do bot, não no /tmp: em painel o /tmp do container é pequeno e
    # o clone (~100 MB) estoura, como no atualizar.sh.
    TMPDIR=$(mktemp -d "$SCRIPT_DIR/.setup.XXXXXX")
    # shellcheck disable=SC2064  # expandir AGORA é o certo: o `mktemp -d` está
    # na linha acima, e adiar deixaria o trap com `rm -rf` vazio se a variável
    # sumisse no caminho.
    trap "rm -rf -- $(printf %q "$TMPDIR")" EXIT
    RAMO=()
    [ -n "$VERSAO" ] && RAMO=(--branch "$VERSAO")
    if ! git clone --depth 1 ${RAMO[@]+"${RAMO[@]}"} "$PUBLIC_REPO" "$TMPDIR/pub" --quiet; then
        echo "      ❌ Não consegui baixar${VERSAO:+ a $VERSAO: confira se essa versão existe} (a rede está ok?)."
        exit 1
    fi
    # Já instalado, o bot atual confere a assinatura, como no atualizar.sh. Contra
    # a versão PEDIDA, não a instalada: voltar para uma mais antiga é o uso daqui.
    if [ -f "$SCRIPT_DIR/esdeath/$BIN_MAQUINA" ]; then
        BAIXADA=$(tr -d '[:space:]' < "$TMPDIR/pub/.version" 2>/dev/null || true)
        ATUAL=$(tr -d '[:space:]' < "$SCRIPT_DIR/.version" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1 || true)
        # Antes da 3.31 ele não conhece --verificar e subiria o bot.
        if [ -n "$ATUAL" ] && [ "$(printf '3.31\n%s\n' "$ATUAL" | sort -V | head -1)" != "3.31" ]; then
            echo "      AVISO: a versão instalada ($ATUAL) não confere assinatura; seguindo sem conferir."
        elif [ -z "$ATUAL" ] || [ "v${BAIXADA#v}" != "$VERSAO" ] \
            || ! (cd "$SCRIPT_DIR" && "esdeath/$BIN_MAQUINA" --verificar "$TMPDIR/pub" "$VERSAO"); then
            echo "      ❌ A versão baixada não passou na conferência; nada foi trocado."
            echo "         Para instalar do zero, apague a pasta esdeath/ e rode de novo."
            exit 1
        fi
    fi
    # Copia binário e scripts
    mkdir -p "$SCRIPT_DIR/esdeath"
    if [ ! -f "$TMPDIR/pub/esdeath/$BIN_MAQUINA" ]; then
        echo "      ❌ A versão baixada não tem o bot para $(uname -m)."
        exit 1
    fi
    for b in esdeath-bot esdeath-bot-aarch64; do
        [ -f "$TMPDIR/pub/esdeath/$b" ] || continue
        # Por rename: `cp` por cima do binário de um bot ligado dá "Text file busy".
        cp "$TMPDIR/pub/esdeath/$b" "$SCRIPT_DIR/esdeath/$b.new.$$"
        chmod +x "$SCRIPT_DIR/esdeath/$b.new.$$"
        mv -f "$SCRIPT_DIR/esdeath/$b.new.$$" "$SCRIPT_DIR/esdeath/$b"
    done
    cp "$TMPDIR/pub/esdeath/bot_config.json.template" "$SCRIPT_DIR/esdeath/bot_config.json.template"
    # Sem o `.version`, a 1ª atualização não tem com o que conferir a assinatura.
    [ -f "$TMPDIR/pub/.version" ] && cp "$TMPDIR/pub/.version" "$SCRIPT_DIR/.version"
    # Copia scripts da raiz se não existirem
    for f in start.sh atualizar.sh; do
        [ ! -f "$SCRIPT_DIR/$f" ] && cp "$TMPDIR/pub/$f" "$SCRIPT_DIR/$f" && chmod +x "$SCRIPT_DIR/$f"
    done
    # Jogos, mídias, frases e respostas prontas: o bot lê do disco. Só o que
    # falta. `cp -n` não serve: conforme o sistema, sai com erro ao pular arquivo.
    (cd "$TMPDIR/pub" && find dados -type f) | while IFS= read -r f; do
        [ -e "$SCRIPT_DIR/$f" ] && continue
        mkdir -p "$SCRIPT_DIR/$(dirname "$f")"
        cp "$TMPDIR/pub/$f" "$SCRIPT_DIR/$f" || echo "      ! não consegui copiar $f"
    done || true
    echo "      Arquivos baixados."
    echo ""
else
    echo "[1/5] Arquivos já presentes (pulando download)."
    echo ""
fi

# ── 2. Cria estrutura de diretórios ─────────────────────────────────────────
echo "[2/5] Criando estrutura de diretórios..."
mkdir -p "$SCRIPT_DIR/dados/DB"
mkdir -p "$SCRIPT_DIR/dados/org/json"
mkdir -p "$SCRIPT_DIR/logs"
echo ""

# ── 3. Configuração interativa do bot_config.json ──────────────────────────
CONFIG="$SCRIPT_DIR/dados/bot_config.json"
TEMPLATE="$SCRIPT_DIR/esdeath/bot_config.json.template"

echo "[3/5] Configurando bot_config.json..."
if [ -f "$CONFIG" ]; then
    echo "      Config já existe em dados/bot_config.json (pulando)."
    echo ""
else
    if [ ! -f "$TEMPLATE" ]; then
        echo "      ERRO: Template não encontrado em $TEMPLATE"
        exit 1
    fi

    echo ""
    echo "  Preencha os dados do bot:"
    echo ""

    read -p "  Nome do bot [ESDEATH BOT]: " BOT_NAME
    BOT_NAME="${BOT_NAME:-ESDEATH BOT}"

    read -p "  Prefixo dos comandos [!]: " BOT_PREFIX
    BOT_PREFIX="${BOT_PREFIX:-!}"

    read -p "  Número do dono (ex: 5511999999999): " BOT_OWNER
    # Confere depois de limpar: "+55 (11)..." vira só dígitos, e algo sem
    # dígito nenhum passava como dono vazio.
    BOT_OWNER=$(printf '%s' "$BOT_OWNER" | tr -cd '0-9')
    while [ -z "$BOT_OWNER" ]; do
        echo "  Número do dono é obrigatório (só os números, com DDI e DDD)."
        read -p "  Número do dono: " BOT_OWNER
        BOT_OWNER=$(printf '%s' "$BOT_OWNER" | tr -cd '0-9')
    done

    read -p "  Emoji do tema [❄️]: " BOT_EMOJI
    BOT_EMOJI="${BOT_EMOJI:-❄️}"

    # Gera config a partir do template substituindo os campos
    # Valores por variável de ambiente: aspas, barras e `|` no nome não quebram
    # o Python nem o sed.
    BOT_NAME="$BOT_NAME" BOT_PREFIX="$BOT_PREFIX" BOT_OWNER="$BOT_OWNER" \
    BOT_EMOJI="$BOT_EMOJI" BOT_TEMPLATE="$TEMPLATE" BOT_CONFIG="$CONFIG" \
    python3 -c "
import json, os
with open(os.environ['BOT_TEMPLATE'], 'r') as f:
    cfg = json.load(f)
cfg['name'] = os.environ['BOT_NAME']
cfg['prefix'] = os.environ['BOT_PREFIX']
cfg['owner'] = os.environ['BOT_OWNER']
cfg['emoji'] = os.environ['BOT_EMOJI']
with open(os.environ['BOT_CONFIG'], 'w') as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
" 2>/dev/null || {
        # Fallback sem python: sed. Escapa o valor para JSON (\ e ") e depois
        # para a substituição do sed (\, & e o delimitador |).
        cp "$TEMPLATE" "$CONFIG"
        sed_val() {
            printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' \
                -e 's/[\\&|]/\\&/g'
        }
        sed -i "s|\"name\": \".*\"|\"name\": \"$(sed_val "$BOT_NAME")\"|" "$CONFIG"
        sed -i "s|\"prefix\": \".*\"|\"prefix\": \"$(sed_val "$BOT_PREFIX")\"|" "$CONFIG"
        sed -i "s|\"owner\": \".*\"|\"owner\": \"$(sed_val "$BOT_OWNER")\"|" "$CONFIG"
        sed -i "s|\"emoji\": \".*\"|\"emoji\": \"$(sed_val "$BOT_EMOJI")\"|" "$CONFIG"
    }

    echo ""
    echo "      Config salvo em dados/bot_config.json"
    echo ""
fi

# ── 4. Verificar chave ──────────────────────────────────────────────────────
echo "[4/5] Verificando chave de acesso..."
# A chave é colada na primeira execução e fica cifrada em apikey.enc (a cifra é
# derivada da máquina, então copiar esse arquivo para outro host não funciona).
if [ -f "$SCRIPT_DIR/dados/org/json/apikey.enc" ]; then
    echo "      Chave já configurada nesta máquina."
    KEY_OK=1
else
    echo "      Ainda não configurada — o bot pede na primeira execução."
    KEY_OK=0
fi

echo ""
echo "========================================"
echo "  Setup completo!"
echo "========================================"
echo ""

if [ "$KEY_OK" = "0" ]; then
    echo "  ⚠️  FALTA APENAS 1 PASSO:"
    echo ""
    echo "     Deixe à mão a chave de acesso que você recebeu"
    echo "     do desenvolvedor e inicie o bot:"
    echo ""
    echo "        bash start.sh"
    echo ""
    echo "     Ele vai pedir a chave — é só colar e dar Enter."
else
    echo "  Tudo pronto! Inicie o bot com:"
    echo "     bash start.sh"
fi
echo ""
echo "  Para atualizar no futuro:"
echo "     bash atualizar.sh"
echo "========================================"
