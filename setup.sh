#!/usr/bin/env bash
# muse-relay-setup — Muse の VM に個人用 Nostr リレー一式を構築するワンショット・インストーラ
#
# 構築するもの:
#   - kojira/strfry フォーク (landingPageFile 対応) をビルドして systemd サービス化
#   - Cloudflare Tunnel で wss://<RELAY_HOST> を公開
#   - relay-stats による統計ページ (毎時更新、OG 画像つき)
#   - 二層ウォッチドッグ (60 秒スクリプト + 5 分エージェント cron 用スクリプト)
#   - relay-discovery 段階1 (自己申告) — 標準で入る (外す場合は WITH_DISCOVERY=0)
#
# 対話ステップは Cloudflare ログインと、最後の rd-setup の質問への回答。それ以外は自動で進む。
# 冪等: 既にあるものはスキップするので、失敗しても再実行すれば続きから進む。
#
# 使い方:
#   RELAY_HOST=m.example.com ./setup.sh
#   RELAY_HOST=m.example.com RELAY_NAME=myrelay ./setup.sh
#
# 環境変数:
#   RELAY_HOST     (必須) リレーのホスト名。例: m.example.com (Cloudflare で管理しているドメイン配下)
#   RELAY_NAME     NIP-11 の name / サービス名の接頭辞。省略時は RELAY_HOST の先頭ラベル
#   BASE           設置先。デフォルト $HOME/nostr-relay (home は再起動・ロールバックでも残る)
#   TIMEZONE       統計の日界。デフォルト Asia/Tokyo
#   TUNNEL_NAME    Cloudflare トンネルの名前。デフォルト muse-relay
#   TUNNEL_ID      既存トンネルの UUID を使う場合に指定
#   WITH_DISCOVERY relay-discovery 段階1の対話セットアップ。デフォルト 1 (入れる)。外すなら 0
#   OPERATOR_PUBKEY 運営者の公開鍵 (hex 64文字)。NIP-11 の pubkey に入り、自己申告に
#                  運営者の p タグが付く。省略時は対話で質問する (空欄でスキップ可)
set -euo pipefail

# ===== 設定 =====
RELAY_HOST="${RELAY_HOST:-}"
RELAY_NAME="${RELAY_NAME:-}"
BASE="${BASE:-$HOME/nostr-relay}"
TIMEZONE="${TIMEZONE:-Asia/Tokyo}"
TUNNEL_NAME="${TUNNEL_NAME:-muse-relay}"
TUNNEL_ID="${TUNNEL_ID:-}"
WITH_DISCOVERY="${WITH_DISCOVERY:-1}"
OPERATOR_PUBKEY="${OPERATOR_PUBKEY:-}"
[ "${1:-}" = "--with-discovery" ] && WITH_DISCOVERY=1
[ "${1:-}" = "--without-discovery" ] && WITH_DISCOVERY=0
PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TPL="$PKG_DIR/templates"
CF="$HOME/bin/cloudflared"
EDGE_ARGS=(--protocol http2 --edge 198.41.192.7:7844 --edge 198.41.192.27:7844 --edge 198.41.200.13:7844 --edge 198.41.200.23:7844)

banner() { printf '\n===== %s =====\n' "$1"; }
info()   { printf '  %s\n' "$1"; }
warn()   { printf '  [warn] %s\n' "$1" >&2; }
die()    { printf '\n[error] %s\n' "$1" >&2; exit 1; }

# テンプレートの __PLACEHOLDER__ を実値に置換して書き出す
esc() { printf '%s' "$1" | sed -e 's/[|&\\]/\\&/g'; }
render() { # render <template> <dest>
  # discovery サービス名は WITH_DISCOVERY=1 のときだけ実名、0 のときは空文字
  # (ウォッチドッグ側は空文字で discovery チェックを無効化する)
  local svc_discovery=""
  [ "$WITH_DISCOVERY" = "1" ] && svc_discovery="${RELAY_NAME}-discovery"
  local node_bin
  node_bin="$(command -v node || echo /usr/bin/node)"
  sed -e "s|__BASE__|$(esc "$BASE")|g" \
      -e "s|__HOME__|$(esc "$HOME")|g" \
      -e "s|__RELAY_HOST__|$(esc "$RELAY_HOST")|g" \
      -e "s|__RELAY_NAME__|$(esc "$RELAY_NAME")|g" \
      -e "s|__TUNNEL_ID__|$(esc "${TUNNEL_ID:-__TUNNEL_ID__}")|g" \
      -e "s|__SVC_STRFRY__|${RELAY_NAME}-strfry|g" \
      -e "s|__SVC_CLOUDFLARED__|${RELAY_NAME}-cloudflared|g" \
      -e "s|__SVC_STATS__|${RELAY_NAME}-relay-stats|g" \
      -e "s|__SVC_DISCOVERY__|$(esc "$svc_discovery")|g" \
      -e "s|__NODE_BIN__|$(esc "$node_bin")|g" \
      -e "s|__TIMEZONE__|$(esc "$TIMEZONE")|g" \
      "$1" > "$2"
}

# ===== 0. 事前チェック =====
step_preflight() {
  banner "0. 事前チェック"
  if [ -z "$RELAY_HOST" ]; then
    if [ -t 0 ]; then
      read -r -p "リレーのホスト名 (例: m.example.com): " RELAY_HOST
    fi
  fi
  [ -n "$RELAY_HOST" ] || die "RELAY_HOST が必要です。例: RELAY_HOST=m.example.com ./setup.sh"
  [ -n "$RELAY_NAME" ] || RELAY_NAME="${RELAY_HOST%%.*}"
  info "RELAY_HOST=$RELAY_HOST RELAY_NAME=$RELAY_NAME BASE=$BASE TIMEZONE=$TIMEZONE"

  local missing=()
  for c in git make g++ python3 node curl unzip cmake perl cc; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    warn "不足しているコマンド: ${missing[*]}"
    warn "先にインストールしてください (例: sudo apt-get install -y build-essential git python3 nodejs curl unzip cmake perl)"
    die "事前チェックで停止しました"
  fi
  if ! sudo -n true 2>/dev/null; then
    warn "パスワードなし sudo が使えません。systemd ユニットの設置に sudo が必要です"
    die "sudo -n が使える環境で実行してください (Muse の VM では通常そのまま使えます)"
  fi
  info "メモリ: $(free -m | awk '/^Mem:/{print "合計 " $2 " MB / 利用可能 " $7 " MB"}')"
  info "前提コマンド: OK"
}

# ===== 1. 依存ライブラリを $BASE/local にそろえる =====
# root ファイルシステムはランタイム更新でロールバックされうるので、
# 実行時に要るライブラリ (libsecp256k1) は home 配下にコピーを置き、
# strfry は LD_LIBRARY_PATH でそちらを読む (ユニットに設定済み)。
step_deps() {
  banner "1. 依存ライブラリ ($BASE/local)"
  mkdir -p "$BASE/local/lib" "$BASE/local/include" "$BASE/local/bin" "$BASE/build"
  if [ ! -f /usr/include/secp256k1.h ] || [ ! -f /usr/include/lmdb.h ]; then
    info "開発パッケージをインストールします (libsecp256k1-dev liblmdb-dev libzstd-dev libssl-dev)"
    sudo -n apt-get update -qq || warn "apt-get update に失敗。既存パッケージで続行します"
    sudo -n apt-get install -y libsecp256k1-dev liblmdb-dev libzstd-dev libssl-dev zlib1g-dev \
      || warn "apt-get install に失敗。ヘッダ/ライブラリがそろわない場合は手動で入れてください"
  fi
  local f h
  for f in /usr/lib/*/libsecp256k1.so* /usr/lib/libsecp256k1.so*; do
    [ -e "$f" ] && cp -a "$f" "$BASE/local/lib/" || true
  done
  for h in zstd.h zdict.h zstd_errors.h secp256k1.h; do
    [ -f "/usr/include/$h" ] && cp "/usr/include/$h" "$BASE/local/include/" || true
  done
  [ -e "$BASE/local/lib/libzstd.so" ] || cp -a /usr/lib/*/libzstd.so "$BASE/local/lib/" 2>/dev/null || true
  # lmdb.h は relay-scan のビルド用 (システムに無ければ単体ヘッダを取得)
  if [ ! -f "$BASE/local/include/lmdb.h" ]; then
    if [ -f /usr/include/lmdb.h ]; then
      cp /usr/include/lmdb.h "$BASE/local/include/"
    else
      curl -fsSL -o "$BASE/local/include/lmdb.h" \
        https://raw.githubusercontent.com/LMDB/lmdb/mdb.master/libraries/liblmdb/lmdb.h
    fi
  fi
  info "local/lib: $(ls "$BASE/local/lib" | tr '\n' ' ')"
}

# ===== 2. flatc 2.0.8 =====
# フォーク同梱の生成済み DB コードが FlatBuffers 2.0.8 を assert するため、
# 公式ソースから flatc 2.0.8 をビルドし、ヘッダ一式もここに置く (手順3でフォーク側へコピー)。
step_flatc() {
  banner "2. flatc 2.0.8 (FlatBuffers)"
  if [ -x "$BASE/local/bin/flatc" ] && "$BASE/local/bin/flatc" --version 2>/dev/null | grep -q "2\.0\.8"; then
    info "flatc 2.0.8 は設置済み。スキップ"
    return
  fi
  local src="$BASE/build/flatbuffers-2.0.8"
  [ -d "$src/.git" ] || git clone --depth 1 -b v2.0.8 https://github.com/google/flatbuffers "$src"
  cmake -S "$src" -B "$src/build" -DFLATBUFFERS_BUILD_TESTS=OFF -DCMAKE_BUILD_TYPE=Release >/dev/null
  cmake --build "$src/build" -j1 --target flatc
  cp "$src/build/flatc" "$BASE/local/bin/flatc"
  info "flatc: $("$BASE/local/bin/flatc" --version)"
}

# ===== 3. kojira/strfry フォークのビルド =====
# landingPageFile (統計ページ表示) はフォーク版の機能。VM が小さいので -j1 / -O1 でビルドする。
step_strfry() {
  banner "3. strfry フォークのビルド (kojira/strfry)"
  local fresh=0
  if [ ! -d "$BASE/src-fork/.git" ]; then
    git clone https://github.com/kojira/strfry "$BASE/src-fork"
    fresh=1
  fi
  # FlatBuffers 2.0.8 のヘッダをフォーク側へ (バージョン不一致だと生成コードの assert で落ちる)
  cp "$BASE"/build/flatbuffers-2.0.8/include/flatbuffers/*.h "$BASE/src-fork/golpe/external/flatbuffers/"
  if [ "$fresh" = 1 ]; then
    (cd "$BASE/src-fork" && make setup-golpe)
  fi
  (cd "$BASE/src-fork" && \
    CPATH="$BASE/local/include" LIBRARY_PATH="$BASE/local/lib" LD_LIBRARY_PATH="$BASE/local/lib" \
    make -j1 OPT="-O1 -g0")
  mkdir -p "$BASE/src"
  cp "$BASE/src-fork/strfry" "$BASE/src/strfry"
  info "strfry: $(LD_LIBRARY_PATH="$BASE/local/lib" "$BASE/src/strfry" --version 2>/dev/null || echo '(version 取得不可。手順10の検証で確認します)')"
}

# ===== 4. strfry.conf と DB ディレクトリ =====
step_conf() {
  banner "4. strfry.conf"
  mkdir -p "$BASE/db"
  if [ -f "$BASE/strfry.conf" ]; then
    cp "$BASE/strfry.conf" "$BASE/strfry.conf.bak-$(date +%Y%m%d%H%M%S)"
    info "既存の strfry.conf をバックアップしました"
  fi
  render "$TPL/strfry.conf.tmpl" "$BASE/strfry.conf"
  info "strfry.conf を生成 (name=$RELAY_NAME, db=$BASE/db/)"
}

# ===== 5. cloudflared とトンネル =====
# 落とし穴 (実測):
#   - QUIC/UDP は通らないので --protocol http2 が必須
#   - サンドボックス DNS は SRV を引けないので --edge でエッジ IP を直指定する
#   - cloudflared 自身の API 呼び出しが環境によっては失敗する。その場合は
#     cert.pem 内の apiToken を curl で使う方式に切り替える (README の「困ったとき」参照)。
#   - 認証情報 JSON は短いキー (a/s/t) 形式。長いキー名で手作りすると edge で弾かれる。
step_cloudflared() {
  banner "5. cloudflared / Cloudflare Tunnel"
  if [ ! -x "$CF" ]; then
    mkdir -p "$HOME/bin"
    curl -fsSL -o "$CF" https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64
    chmod +x "$CF"
  fi
  info "cloudflared: $("$CF" --version | head -1)"

  if [ ! -f "$HOME/.cloudflared/cert.pem" ]; then
    banner "対話ステップ: Cloudflare にログインします"
    cat <<'EOF'
  ブラウザで Cloudflare の認可ページが開きます (この VM のブラウザで操作してください)。
  リレーのホスト名を含むゾーン (ドメイン) を選択して許可してください。
  完了したら、このターミナルに戻ってきます。
EOF
    read -r -p "  準備ができたら Enter を押してください (cloudflared tunnel login を起動します) " _
    "$CF" tunnel login
  fi

  if [ -z "$TUNNEL_ID" ]; then
    TUNNEL_ID="$("$CF" tunnel list 2>/dev/null | awk -v n="$TUNNEL_NAME" '$2==n{print $1}' | head -1 || true)"
  fi
  if [ -z "$TUNNEL_ID" ]; then
    if "$CF" tunnel create "$TUNNEL_NAME"; then
      TUNNEL_ID="$(basename "$(ls -t "$HOME"/.cloudflared/*.json 2>/dev/null | head -1)" .json)"
    else
      cat <<EOF

  [error] cloudflared でのトンネル作成に失敗しました。
  この VM では cloudflared 自身の API 呼び出しが失敗することがあります。
  その場合は README の「困ったとき: トンネルが作れない」を参照して
  API トークン方式でトンネルを作成し、UUID を指定して再実行してください:

    TUNNEL_ID=<tunnel-id> RELAY_HOST=$RELAY_HOST ./setup.sh

EOF
      exit 1
    fi
  fi
  info "トンネル: $TUNNEL_NAME ($TUNNEL_ID)"

  "$CF" tunnel route dns "$TUNNEL_NAME" "$RELAY_HOST" \
    || warn "DNS 登録に失敗しました (既存レコードの可能性があります)。Cloudflare ダッシュボードで CNAME: $RELAY_HOST → $TUNNEL_ID.cfargotunnel.com (proxied) を確認してください"

  render "$TPL/config.yml.tmpl" "$HOME/.cloudflared/config.yml"
  info "~/.cloudflared/config.yml を生成 (ingress: $RELAY_HOST → http://127.0.0.1:7777)"
}

# ===== 6. systemd ユニット =====
# ユニットの原本は $BASE/systemd/ (home = 永続) に置き、/etc へはコピーを入れる。
# ランタイム更新で /etc がロールバックされても、ウォッチドッグが原本から戻せる。
step_units() {
  banner "6. systemd ユニット"
  mkdir -p "$BASE/systemd"
  render "$TPL/strfry.service.tmpl"      "$BASE/systemd/${RELAY_NAME}-strfry.service"
  render "$TPL/cloudflared.service.tmpl" "$BASE/systemd/${RELAY_NAME}-cloudflared.service"
  render "$TPL/relay-stats.service.tmpl" "$BASE/systemd/${RELAY_NAME}-relay-stats.service"
  sudo -n cp "$BASE/systemd/${RELAY_NAME}-strfry.service" \
             "$BASE/systemd/${RELAY_NAME}-cloudflared.service" \
             "$BASE/systemd/${RELAY_NAME}-relay-stats.service" /etc/systemd/system/
  sudo -n systemctl daemon-reload
  sudo -n systemctl enable "${RELAY_NAME}-strfry" "${RELAY_NAME}-cloudflared" "${RELAY_NAME}-relay-stats"
  sudo -n systemctl start "${RELAY_NAME}-strfry" "${RELAY_NAME}-cloudflared"
  info "サービスを起動しました: ${RELAY_NAME}-strfry / ${RELAY_NAME}-cloudflared (relay-stats は手順8で起動)"
}

# ===== 7. ウォッチドッグ (スクリプト側) =====
# 二層のうち「スクリプト層」を置く。エージェント側の登録 (フックと cron) は
# スクリプトでは行えないので、手順の最後と README に依頼文を出す。
step_watchdog() {
  banner "7. ウォッチドッグ (スクリプト)"
  render "$TPL/watchdog-agent.sh.tmpl" "$BASE/watchdog-agent.sh"
  chmod +x "$BASE/watchdog-agent.sh"
  mkdir -p "$HOME/hooks/scripts"
  render "$TPL/relay-watchdog-hook.sh.tmpl" "$HOME/hooks/scripts/${RELAY_NAME}-watchdog.sh"
  chmod +x "$HOME/hooks/scripts/${RELAY_NAME}-watchdog.sh"
  info "watchdog-agent.sh と フック用スクリプト (${RELAY_NAME}-watchdog.sh) を設置しました"
}

# ===== 8. relay-stats (統計ページ) =====
# run.sh の第1引数は「ホスト名」を渡すこと。テンプレートが wss://<name> と表示するため、
# リレーの表示名を渡すと wss://<表示名> という誤ったアドレスがページに出る (実体験)。
step_stats() {
  banner "8. relay-stats (統計ページ)"
  [ -d "$BASE/relay-stats/.git" ] || git clone https://github.com/kojira/relay-stats "$BASE/relay-stats"
  (cd "$BASE/relay-stats" && cc -O2 -Wall -o relay-scan src/relay-scan.c -I"$BASE/local/include" -llmdb)
  if [ ! -d "$BASE/relay-stats/venv" ]; then
    (cd "$BASE/relay-stats" && python3 -m venv venv && ./venv/bin/pip install -q -r requirements.txt)
  fi
  if [ ! -f "$BASE/relay-stats/lib/lid.176.ftz" ]; then
    curl -fsSL -o "$BASE/relay-stats/lib/lid.176.ftz" \
      https://dl.fbaipublicfiles.com/fasttext/supervised-models/lid.176.ftz
  fi
  [ -f "$BASE/relay-stats/relay-stats.conf" ] || printf 'TIMEZONE=%s\n' "$TIMEZONE" > "$BASE/relay-stats/relay-stats.conf"

  # OG 画像用: Chrome for Testing の headless shell (公式バイナリ配布) を home に置く
  if [ ! -x "$BASE/chrome/chrome-headless-shell-linux64/chrome-headless-shell" ]; then
    local ver zip=/tmp/chrome-headless-shell.zip
    ver="$(curl -fsSL https://googlechromelabs.github.io/chrome-for-testing/last-known-good-versions.json \
      | python3 -c "import sys, json; print(json.load(sys.stdin)['channels']['Stable']['version'])")"
    curl -fsSL -o "$zip" "https://storage.googleapis.com/chrome-for-testing-public/$ver/linux64/chrome-headless-shell-linux64.zip"
    mkdir -p "$BASE/chrome"
    unzip -oq "$zip" -d "$BASE/chrome"
    info "Chrome for Testing headless shell $ver を設置"
  fi
  render "$TPL/chrome-nosandbox.sh.tmpl" "$BASE/chrome/chrome-nosandbox.sh"
  chmod +x "$BASE/chrome/chrome-nosandbox.sh"

  (cd "$BASE/relay-stats" && ./run.sh "$RELAY_HOST" "$BASE/db")
  sudo -n systemctl start "${RELAY_NAME}-relay-stats" || warn "relay-stats サービスの起動に失敗。systemctl status ${RELAY_NAME}-relay-stats で確認してください"
  info "統計ページを生成し、毎時更新サービスを起動しました"
}

# ===== 9. relay-discovery 段階1: 自己申告 (標準) =====
# rd-setup の質問 (申告ポリシーの選択) は対話のまま残し、その後の機械的な仕上げ
# (strfry.conf への self 行の記入、常駐サービスの設置、ウォッチドッグ対象化) は
# ここで自動化する。手作業の仕上げは「あとでやる」では広まらないため。
step_discovery() {
  banner "9. relay-discovery 段階1 (自己申告)"
  if [ "$WITH_DISCOVERY" != "1" ]; then
    info "スキップ (WITH_DISCOVERY=0 が指定されています。あとから入れる場合は WITH_DISCOVERY=1 で再実行)"
    return
  fi
  cat <<'EOF'
  relay-discovery は、リレーが自分の状態と方針を5分ごとに kind 30166 イベントで
  知らせる仕組みです (https://kojira.github.io/relay-discovery/)。
  常駐プログラムが1つ増えます (Node.js、メモリ 70〜100 MB 程度)。
  セットアップは対話式で、申告ポリシーに関する質問に答えてください。
  その後の仕上げ (strfry.conf への self 行の記入、運営者の公開鍵の記入、
  自己申告の出す先の設定、常駐サービスの設置・起動、ウォッチドッグの
  対象化) はこのスクリプトが自動で行います。
EOF
  [ -d "$BASE/relay-discovery/.git" ] || git clone https://github.com/kojira/relay-discovery "$BASE/relay-discovery"
  (cd "$BASE/relay-discovery" && npm ci --omit=dev)
  (cd "$BASE/relay-discovery" && node bin/setup.js)

  # --- 仕上げ (自動) ---
  # リレーの公開鍵を、config.json の secretKeyFile が指す鍵ファイルから導出する。
  # 鍵の形式判定は relay-discovery 本体 (src/config.js の loadSecretKey) と同じ:
  # nsec 始まりなら bech32 デコード、それ以外は hex。
  local cfg="$HOME/.relay-discovery/config.json"
  local pubkey=""
  if [ -f "$cfg" ]; then
    pubkey="$(cd "$BASE/relay-discovery" && node --input-type=module -e '
      import { readFileSync } from "node:fs";
      import { getPublicKey } from "nostr-tools/pure";
      import { hexToBytes } from "@noble/hashes/utils.js";
      import { decode } from "nostr-tools/nip19";
      const cfg = JSON.parse(readFileSync(process.argv[1], "utf8"));
      const raw = readFileSync(cfg.secretKeyFile, "utf8").trim();
      const sk = raw.startsWith("nsec") ? decode(raw).data : hexToBytes(raw);
      console.log(getPublicKey(sk));
    ' "$cfg" 2>/dev/null || true)"
  fi
  if ! printf '%s' "$pubkey" | grep -qE '^[0-9a-f]{64}$'; then
    warn "リレーの公開鍵を導出できませんでした ($cfg を確認してください)。self 行の記入と常駐サービスの設置をスキップします"
    return
  fi

  # strfry.conf の self 行に公開鍵を入れる (strfry は設定を自動で読み直すので再起動不要)
  if grep -q "self = \"$pubkey\"" "$BASE/strfry.conf"; then
    info "strfry.conf の self は設定済みです"
  elif grep -qE '^[[:space:]]*self = ' "$BASE/strfry.conf"; then
    [ -f "$BASE/strfry.conf.pre-discovery-backup" ] \
      || cp "$BASE/strfry.conf" "$BASE/strfry.conf.pre-discovery-backup"
    sed -i -E "s|^([[:space:]]*self = )\"[^\"]*\"|\1\"$pubkey\"|" "$BASE/strfry.conf"
    info "strfry.conf の self にリレーの公開鍵を設定しました (再起動不要)"
  else
    warn "strfry.conf に self 行が見つかりません。relay.info の中に self = \"$pubkey\" を手で足してください"
  fi

  # 運営者の公開鍵 (NIP-11 の pubkey)。入れておくと自己申告 (kind 30166) に
  # 運営者の p タグが付き、誰のリレーか分かるようになる。
  # OPERATOR_PUBKEY 環境変数があれば質問しない。空欄ならスキップ。
  local operator_pubkey="$OPERATOR_PUBKEY"
  if [ -z "$operator_pubkey" ] && [ -t 0 ]; then
    read -r -p "  運営者 (あなた) の公開鍵 hex 64文字 (空欄でスキップ): " operator_pubkey || operator_pubkey=""
  fi
  if [ -z "$operator_pubkey" ]; then
    info "運営者の公開鍵はスキップしました (自己申告に運営者の p タグは付きません。あとから OPERATOR_PUBKEY=... で再実行すれば入れられます)"
  elif ! printf '%s' "$operator_pubkey" | grep -qE '^[0-9a-f]{64}$'; then
    warn "運営者の公開鍵の形式が違います (hex 64文字)。pubkey 行の記入をスキップします"
  elif grep -q "pubkey = \"$operator_pubkey\"" "$BASE/strfry.conf"; then
    info "strfry.conf の pubkey は設定済みです"
  elif grep -qE '^[[:space:]]*pubkey = ' "$BASE/strfry.conf"; then
    [ -f "$BASE/strfry.conf.pre-discovery-backup" ] \
      || cp "$BASE/strfry.conf" "$BASE/strfry.conf.pre-discovery-backup"
    sed -i -E "s|^([[:space:]]*pubkey = )\"[^\"]*\"|\1\"$operator_pubkey\"|" "$BASE/strfry.conf"
    info "strfry.conf の pubkey に運営者の公開鍵を設定しました (再起動不要)"
  else
    warn "strfry.conf に pubkey 行が見つかりません。relay.info の中に pubkey = \"$operator_pubkey\" を手で足してください"
  fi

  # 自己申告の出す先 (publishTo) に、読み取り用の公開リレーを既定で足す。
  # 自分自身だけに出すと、ほかのリレーやクライアントから申告が見えない。
  # x/n は国別ブロックがなく、US 出口の VM からでも届くことを実測済み (2026-12-12)。
  # 既存の出す先は順序も含めて残し、足りない分だけ末尾に足す。
  local publish_to
  if publish_to="$(node -e '
    const fs = require("node:fs");
    const path = process.argv[1];
    const cfg = JSON.parse(fs.readFileSync(path, "utf8"));
    const defaults = ["wss://x.kojira.io", "wss://n.kojira.io"];
    const cur = Array.isArray(cfg.publishTo) ? cfg.publishTo : [];
    const merged = [...new Set(cur)];
    for (const u of defaults) if (!merged.includes(u)) merged.push(u);
    if (JSON.stringify(merged) !== JSON.stringify(cur)) {
      cfg.publishTo = merged;
      fs.writeFileSync(path, JSON.stringify(cfg, null, 2) + "\n");
    }
    console.log(merged.join(", "));
  ' "$cfg" 2>/dev/null)"; then
    info "自己申告の出す先 (publishTo): $publish_to"
  else
    warn "config.json の publishTo を更新できませんでした ($cfg を確認してください)。自己申告は自リレーのみに届く状態です"
  fi

  # 常駐サービスを設置して起動する (原本は $BASE/systemd/、/etc へはコピー)。
  # ウォッチドッグは手順7で描画済みのスクリプトが discovery サービスも見る。
  mkdir -p "$BASE/systemd"
  render "$TPL/discovery.service.tmpl" "$BASE/systemd/${RELAY_NAME}-discovery.service"
  sudo -n cp "$BASE/systemd/${RELAY_NAME}-discovery.service" /etc/systemd/system/
  sudo -n systemctl daemon-reload
  sudo -n systemctl enable "${RELAY_NAME}-discovery"
  sudo -n systemctl start "${RELAY_NAME}-discovery" \
    || warn "discovery サービスの起動に失敗。systemctl status ${RELAY_NAME}-discovery で確認してください"
  info "relay-discovery の常駐サービス (${RELAY_NAME}-discovery) を設置・起動しました (ウォッチドッグの対象にも入っています)"
}

# ===== 10. 検証 =====
step_verify() {
  banner "10. 検証"
  cp "$PKG_DIR/ws-test.mjs" "$BASE/ws-test.mjs"
  local fail=0
  if curl -s -m 10 -H 'Accept: application/nostr+json' http://127.0.0.1:7777/ | grep -q "\"name\":\"$RELAY_NAME\""; then
    info "ローカル NIP-11: OK (name=$RELAY_NAME)"
  else
    warn "ローカル NIP-11 が応答しません。systemctl status ${RELAY_NAME}-strfry を確認してください"; fail=1
  fi
  if node "$BASE/ws-test.mjs" >/dev/null 2>&1; then
    info "WebSocket 往復 (署名つき投稿→取得→改竄署名の拒否): OK"
  else
    warn "WebSocket 往復テストに失敗しました。node $BASE/ws-test.mjs で詳細を確認してください"; fail=1
  fi
  local i ok=0
  for i in $(seq 1 9); do
    if curl -s -m 10 -H 'Accept: application/nostr+json' "https://$RELAY_HOST/" | grep -q "\"name\":\"$RELAY_NAME\""; then ok=1; break; fi
    sleep 10
  done
  if [ "$ok" = 1 ]; then
    info "公開 NIP-11 (https://$RELAY_HOST/): OK"
  else
    warn "公開 NIP-11 がまだ応答しません。トンネル接続に時間がかかっている可能性があります。数分後に curl で再確認してください"; fail=1
  fi
  if [ "$WITH_DISCOVERY" = "1" ] && [ "$ok" = 1 ]; then
    if curl -s -m 10 -H 'Accept: application/nostr+json' "https://$RELAY_HOST/" | grep -qE '"self":"[0-9a-f]{64}"'; then
      info "公開 NIP-11 の self (自己申告の鍵): OK"
    else
      warn "公開 NIP-11 に self が出ていません。strfry.conf の self 行を確認してください (設定の読み直しに少し時間がかかる場合があります)"
    fi
    if curl -s -m 10 -H 'Accept: application/nostr+json' "https://$RELAY_HOST/" | grep -qE '"pubkey":"[0-9a-f]{64}"'; then
      info "公開 NIP-11 の pubkey (運営者): OK"
    else
      warn "公開 NIP-11 に pubkey が出ていません。自己申告に運営者の p タグは付きません (OPERATOR_PUBKEY=... で再実行すれば入れられます)"
    fi
  fi
  local title
  title="$(curl -s -m 10 -H 'Accept: text/html' "https://$RELAY_HOST/" | grep -o '<title>[^<]*</title>' | head -1 || true)"
  info "統計ページ title: ${title:-（未取得）}"
  local count
  count="$(LD_LIBRARY_PATH="$BASE/local/lib" "$BASE/src/strfry" --config "$BASE/strfry.conf" export 2>/dev/null | wc -l)"
  info "保存イベント数: $count"

  banner "完了"
  cat <<EOF
  リレーは wss://$RELAY_HOST で公開されています。

  置き場所:
    本体・設定・DB        $BASE/ (strfry.conf, db/, src/strfry)
    ユニット原本          $BASE/systemd/ (コピーが /etc/systemd/system/)
    統計ページ            $BASE/relay-stats/www/index.html (毎時更新)
    ウォッチドッグ        $BASE/watchdog-agent.sh / $HOME/hooks/scripts/${RELAY_NAME}-watchdog.sh
    ウォッチドッグのログ  $BASE/watchdog-log.md

  ★ 最後に、Muse エージェントへ次の2つの登録を依頼してください (README に文面があります):
    1. フック: $HOME/hooks/scripts/${RELAY_NAME}-watchdog.sh を 60 秒間隔でポーリング
    2. cron: 5 分間隔で $BASE/watchdog-agent.sh を実行し、1行目の判定を読むだけの見張り
  この登録が済むまでは、再起動のたびに手動復旧が必要な状態です。
EOF
  [ "$fail" = 0 ] || warn "一部の検証が失敗しています。上の [warn] を確認してください (再実行は冪等です)"
}

main() {
  step_preflight
  step_deps
  step_flatc
  step_strfry
  step_conf
  step_cloudflared
  step_units
  step_watchdog
  step_stats
  step_discovery
  step_verify
}

main "$@"
