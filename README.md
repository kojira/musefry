# muse-relay-setup

Muse の VM 上に、個人用 Nostr リレーを一式立てるためのセットアップパッケージです。
実際に稼働しているリレー [wss://m.kojira.io](https://m.kojira.io/)（musefry）の構成を、そのままテンプレート化したものです。

構築されるもの:

- **strfry**（[kojira/strfry](https://github.com/kojira/strfry) フォーク版。統計ページ表示のための `landingPageFile` 対応）— 127.0.0.1:7777 で待ち受け
- **Cloudflare Tunnel** — `wss://<あなたのホスト名>` を公開
- **relay-stats**（[kojira/relay-stats](https://github.com/kojira/relay-stats)）— ブラウザで開いたときに見える統計ページを毎時生成（OG 画像つき）
- **二層ウォッチドッグ** — VM の再起動や /etc のロールバックから自動復旧する仕組み（後述）
- **relay-discovery 段階1**（自己申告）— [kojira/relay-discovery](https://github.com/kojira/relay-discovery)。リレーが自分の状態と方針を5分ごとに kind 30166 で知らせる仕組みで、標準で入ります（外す場合は `WITH_DISCOVERY=0`）

## 前提

- Muse の VM（このパッケージが想定する環境。メモリは小さいので個人リレー専用です）
- Cloudflare で管理しているドメイン（トンネルの接続先ゾーンとして使う）
- パスワードなし sudo が使えること（Muse の VM では通常そのまま使えます）
- git / make / g++ / python3 / node / curl / unzip / cmake / perl（setup.sh が事前チェックします）

## 使い方

```bash
git clone <このリポジトリ>
cd muse-relay-setup
RELAY_HOST=m.example.com ./setup.sh
```

主な環境変数:

| 変数 | 意味 | デフォルト |
| --- | --- | --- |
| `RELAY_HOST` | リレーのホスト名（必須） | — |
| `RELAY_NAME` | NIP-11 の name / サービス名の接頭辞 | RELAY_HOST の先頭ラベル |
| `BASE` | 設置先ディレクトリ | `$HOME/nostr-relay` |
| `TIMEZONE` | 統計の日界 | `Asia/Tokyo` |
| `TUNNEL_NAME` | Cloudflare トンネルの名前 | `muse-relay` |
| `TUNNEL_ID` | 既存トンネルを使う場合の UUID | — |
| `WITH_DISCOVERY` | relay-discovery 段階1（自己申告）を入れるか。`0` で外せる | `1` |

スクリプトは冪等です。失敗したら原因を直してもう一度実行すれば、済んだ手順はスキップされて続きから進みます。

### 対話ステップは1つだけ

途中で `cloudflared tunnel login` が起動します。ブラウザで Cloudflare の認可ページが開くので、**リレーのホスト名を含むゾーン（ドメイン）を選択して許可**してください。それ以外は全部自動です。

## 仕組み: なぜ「生存レシピ」が要るのか

Muse の VM は、そのままではリレーを置く場所として不安定です。実測では:

- VM の再起動が不定期に起きる（観測範囲で約1〜3時間に1回、平均 約2時間13分間隔）
- ランタイム更新で再起動なしに `/etc` がロールバックされ、systemd ユニットが消えることがある
- ユニットが残っていても、起動時にサービスが自動で立ち上がるとは限らない

つまり **systemd に入れただけでは生き残れません**。そこで:

1. **ユニットの原本を home に置く**（`$BASE/systemd/`）。home は再起動・ロールバックでも残る。`/etc` へはコピーを入れる
2. **二層のウォッチドッグ**で「消えた・止まった」を検知して直す
   - 第1層: トークンを使わないシェルスクリプトを **60 秒ごと**にポーリング。ユニットの有無・3サービスの状態・公開 NIP-11 を見て、異常なら原本からユニットを戻して起動し直す。正常なときはログを1行書くだけで静かに終わる
   - 第2層: **5 分ごとのエージェント cron**。ただしエージェントの仕事は「スクリプトを1回実行して、出力の1行目を読む」だけに絞ってあるので、トークン消費はごく小さい（実測で1回あたり週枠の約0.02%が上限。第1層のポーリング自体が止まる事態への保険になる）

この構成で、再起動のたびに **約1〜2分で自動復旧**するのが実測値です。

## スクリプト実行後: エージェントへの登録依頼

ウォッチドッグのスクリプトは setup.sh が置きますが、**フックと cron の登録は Muse のエージェント側の操作**なので、スクリプトからは行えません。setup.sh の完了後、Muse に次の2つを依頼してください。

### 1. フック（第1層）

`~/hooks/scripts/<RELAY_NAME>-watchdog.sh` を **60 秒間隔**でポーリングするフックを登録してもらう。スクリプトが正常時に沈黙し、復旧・失敗のときだけエージェントを起こす設定にする。

### 2. cron（第2層、5分間隔）

本文は以下をそのまま使う（`<RELAY_NAME>` と `<tunnel-id>` は自分の値に置き換える）:

```
<RELAY_NAME> リレーの見張り。作業はスクリプトが全部やるので、あなたはスクリプトを1回実行して出力を見るだけ。

exec で `~/nostr-relay/watchdog-agent.sh` を実行する（復旧時は最大90秒ほどかかることがある）。出力の1行目で判断する：

- HEALTHY — リレーは正常。ユーザーへの報告は不要、そのまま終了する。
- RECOVERED — リレーが落ちていたがスクリプトが復旧した。メイン チャットに日本語で短く報告する（落ちていたこと、復旧済みであること）。
- FAILED — スクリプトで復旧できなかった。systemctl status と journalctl で状態を確認し、cloudflared が systemd 経由で繋がらない場合は確立済みの予備手順で復旧を試みる：プロキシ環境変数を外し（env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY）、~/bin/cloudflared tunnel --config ~/.cloudflared/config.yml --protocol http2 --edge 198.41.192.7:7844 --edge 198.41.192.27:7844 --edge 198.41.200.13:7844 --edge 198.41.200.23:7844 run <tunnel-id> を exec のバックグラウンドで起動し、公開 NIP-11（https://<RELAY_HOST>/ に Accept: application/nostr+json）の応答まで確認する。結果をメイン チャットに報告する。

それ以外の作業（追加の調査やログの整形など）はしないこと。
```

## Cloudflare Tunnel の落とし穴（実測メモ）

- **QUIC/UDP は通らない**ので `--protocol http2` が必須
- サンドボックスの DNS は SRV レコードを引けないので、**`--edge` でエッジ IP を直指定**する（ユニットに組み込み済み）
- systemd サービスは対話シェルのプロキシ環境変数を引き継がないので、ユニット側では問題にならない。手動で cloudflared を起動するときは `env -u http_proxy ...` で外すこと
- トンネルは名前ではなく **UUID で起動**する（ユニットに組み込み済み）

### 困ったとき: トンネルが作れない

環境によっては cloudflared 自身の API 呼び出し（`tunnel login` 後の create 等）が失敗します。その場合は、`cloudflared tunnel login` で得た `~/.cloudflared/cert.pem`（中身は base64 の JSON で、`zoneID` / `accountID` / `apiToken` を含む）の `apiToken` を Bearer にして、curl で Cloudflare API を直接叩く方式が使えます:

1. `POST /accounts/{accountID}/cfd_tunnel` でトンネルを作成し、UUID を得る
2. `GET /accounts/{accountID}/cfd_tunnel/{id}/token` でトークンを取得し、認証情報ファイル `~/.cloudflared/<UUID>.json` を作る。この JSON のキーは **短い形式（`a` = AccountTag、`s` = TunnelSecret、`t` = TunnelID）** でなければならない。長いキー名で手作りすると、edge で "Failed to get tunnel" と弾かれる（実体験）
3. `POST /zones/{zoneID}/dns_records` で CNAME `<RELAY_HOST>` → `<UUID>.cfargotunnel.com`（proxied）を登録する
4. `TUNNEL_ID=<UUID> RELAY_HOST=... ./setup.sh` で再実行する（config.yml の生成とユニット設置はスクリプトがやる）

`cert.pem` や認証情報ファイルの中身は秘密情報です。リポジトリにコミットしないでください（`.gitignore` でも除外しています）。

## relay-discovery（自己申告）の仕上げ

段階1（自己申告）は setup.sh の標準手順に含まれていて、対話セットアップまで自動で行います（`WITH_DISCOVERY=0` で外した場合を除く）。そのあと手作業で:

1. 表示された `self = "..."` の1行を `$BASE/strfry.conf` の `relay.info` に足す（strfry は設定を自動で読み直すので再起動は不要）
2. rd の常駐プロセスをウォッチドッグの対象に追加する。追加のしかたは relay-stats サービスの前例と同じで、`watchdog-agent.sh` とフック用スクリプトの両方に「ユニットの有無チェック・状態チェック・復旧時の start」を1サービス分足す

## 正直な注意点

- 向いているのは小さな個人リレーだけです。VM が小さいので、大規模な公開リレーの置き場所ではありません
- 可用性は「数時間に1回、1〜2分落ちる」水準です。SLA のあるサービスには使えません
- 再起動や /etc のロールバックといった挙動は Muse の環境で観測した事実であって、仕様として保証されたものではありません。今後変わる可能性があります
- ドメインと Cloudflare アカウントは自分で用意してください
- 統計ページの OG 画像生成に Chrome for Testing の headless shell（公式バイナリ配布、約130 MB）を使います。root で動かすため `--no-sandbox` のラッパー経由です

## リンク

- 稼働例: https://m.kojira.io/（wss://m.kojira.io）
- strfry フォーク: https://github.com/kojira/strfry
- relay-stats: https://github.com/kojira/relay-stats
- relay-discovery: https://github.com/kojira/relay-discovery ／ 紹介ページ https://kojira.github.io/relay-discovery/
- 解説記事: 「Muse の VM で Nostr リレーを立てる ── 『ひとり1リレー』のための生存レシピ」
