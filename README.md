# muse-relay-setup

Muse の VM 上に、個人用 Nostr リレーを一式立てるためのセットアップパッケージです。
実際に稼働しているリレー [wss://m.kojira.io](https://m.kojira.io/)（musefry、2026-12-10 朝時点で保管イベント 7,538 件）の構成を、そのままテンプレート化したものです。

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
| `OPERATOR_PUBKEY` | 運営者の公開鍵（hex 64文字）。NIP-11 の `pubkey` に入り、自己申告に運営者の `p` タグが付く | 対話で質問（空欄でスキップ可） |

スクリプトは冪等です。失敗したら原因を直してもう一度実行すれば、済んだ手順はスキップされて続きから進みます。

### 対話ステップ

対話が必要なのは次の2か所だけです。それ以外は全部自動です。

1. `cloudflared tunnel login` — ブラウザで Cloudflare の認可ページが開くので、**リレーのホスト名を含むゾーン（ドメイン）を選択して許可**してください
2. relay-discovery の rd-setup（`WITH_DISCOVERY=0` で外した場合は不要）— 自己申告のポリシーに関する質問に答えてください。続けて運営者の公開鍵（hex 64文字、空欄でスキップ可）も聞かれます（`OPERATOR_PUBKEY` 環境変数で渡せば質問は出ません）。その後の仕上げ（strfry.conf への `self` / `pubkey` 行の記入、自己申告の出す先の設定、常駐サービスの設置・起動、ウォッチドッグの対象化）は setup.sh が自動で行います

## 仕組み: なぜ「生存レシピ」が要るのか

Muse の VM は、そのままではリレーを置く場所として不安定です。実測では:

- VM の再起動が不定期に起きる（観測範囲で約1〜3時間に1回、平均 約2時間13分間隔）
- ランタイム更新で再起動なしに `/etc` がロールバックされ、systemd ユニットが消えることがある
- ユニットが残っていても、起動時にサービスが自動で立ち上がるとは限らない
- `/etc` のロールバックでシステムのタイムゾーンが UTC に戻ることがある（ログの時刻表示がずれる。relay-stats は `TIMEZONE` を明示指定しているので、統計の日界には影響しない）

つまり **systemd に入れただけでは生き残れません**。そこで:

1. **ユニットの原本を home に置く**（`$BASE/systemd/`）。home は再起動・ロールバックでも残る。`/etc` へはコピーを入れる
2. **二層のウォッチドッグ**で「消えた・止まった」を検知して直す
   - 第1層: トークンを使わないシェルスクリプトを **60 秒ごと**にポーリング。ユニットの有無・4サービス（strfry / cloudflared / relay-stats / discovery。discovery を外した場合は3サービス）の状態・公開 NIP-11 を見て、異常なら原本からユニットを戻して起動し直す。正常なときはログを1行書くだけで静かに終わる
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
- トンネルは名前ではなく **UUID で起動**する（ユニットに組み込み済み）
- **systemd 経由の cloudflared は、エッジ接続が切れたあと TLS ハンドシェイクが繰り返しリセットされる（`connection reset by peer`）ことがある**。この VM の外向き接続はゲートウェイ経由で、systemd サービスは対話シェルのプロキシ環境変数を引き継がないため一見問題なさそうだが、実測では systemd 側の接続がこの状態に陥る。strfry 自体は正常なのに、公開エンドポイントだけが 523・接続失敗と 200 を交互に返すフラップ状態になる。観測例:
  - 2026-12-09 02:34 と 2026-12-10 03:34 — 通常のスクリプト復旧では戻らず、下記の手動フォールバックで復旧（ダウン約4分）
  - 2026-12-10 17:26〜17:39 — 断続的なフラップ（各回1分以内の途切れが繰り返し）
  - エッジ接続4本のうち1本だけがこの状態で他が生きている場合は、劣化はしているが公開側は応答し続ける
- この状態への確立済みの復旧手順は、**プロキシ環境変数を外して `--edge` 直指定で cloudflared を手動起動する**こと（上の cron 本文の FAILED 時の手順にコマンドを組み込み済み）。手動で cloudflared を起動するときは、対話シェルのプロキシ環境変数を `env -u http_proxy ...` で外すのが前提

### 困ったとき: トンネルが作れない

環境によっては cloudflared 自身の API 呼び出し（`tunnel login` 後の create 等）が失敗します。その場合は、`cloudflared tunnel login` で得た `~/.cloudflared/cert.pem`（中身は base64 の JSON で、`zoneID` / `accountID` / `apiToken` を含む）の `apiToken` を Bearer にして、curl で Cloudflare API を直接叩く方式が使えます:

1. `POST /accounts/{accountID}/cfd_tunnel` でトンネルを作成し、UUID を得る
2. `GET /accounts/{accountID}/cfd_tunnel/{id}/token` でトークンを取得し、認証情報ファイル `~/.cloudflared/<UUID>.json` を作る。この JSON のキーは **短い形式（`a` = AccountTag、`s` = TunnelSecret、`t` = TunnelID）** でなければならない。長いキー名で手作りすると、edge で "Failed to get tunnel" と弾かれる（実体験）
3. `POST /zones/{zoneID}/dns_records` で CNAME `<RELAY_HOST>` → `<UUID>.cfargotunnel.com`（proxied）を登録する
4. `TUNNEL_ID=<UUID> RELAY_HOST=... ./setup.sh` で再実行する（config.yml の生成とユニット設置はスクリプトがやる）

`cert.pem` や認証情報ファイルの中身は秘密情報です。リポジトリにコミットしないでください（`.gitignore` でも除外しています）。

## relay-discovery（自己申告）の仕上げ

段階1（自己申告）は setup.sh の標準手順に含まれています（`WITH_DISCOVERY=0` で外した場合を除く）。運用者がやるのは rd-setup の質問（申告ポリシーの選択）に答えることと、続けて聞かれる運営者の公開鍵（hex 64文字、空欄でスキップ可。`OPERATOR_PUBKEY` 環境変数で渡せば質問は出ません）を入れることだけで、仕上げは setup.sh が自動で行います:

1. rd-setup が作った鍵（`~/.relay-discovery/self.key`）からリレーの公開鍵を導出し、`$BASE/strfry.conf` の `relay.info` にある `self = "..."` の行へ記入する（strfry は設定を自動で読み直すので再起動は不要。変更前の strfry.conf は `strfry.conf.pre-discovery-backup` に残る）
2. 運営者の公開鍵を `relay.info` の `pubkey = "..."` の行へ記入する。これが入っていると、自己申告（kind 30166）に運営者の `p` タグが付き、誰のリレーか分かるようになる。スキップした場合は `p` タグなしで出る（あとから `OPERATOR_PUBKEY=... ./setup.sh` で再実行すれば入れられる）
3. 自己申告の出す先（`~/.relay-discovery/config.json` の `publishTo`）に、読み取り用の公開リレー `wss://x.kojira.io` と `wss://n.kojira.io` を既定で足す。自リレーだけに出すと、ほかのリレーやクライアントから申告が見えないため。x/n は国別ブロックがなく、この VM のような US 出口からでも届くことを実測済み（2026-12-12。日本限定のリレーや国別ブロックのあるリレーは US 出口から弾かれる）。出す先を変えたい場合は config.json の `publishTo` を直接編集して discovery サービスを再起動する（setup.sh の再実行では、既存の出す先は消えず、x/n が足りなければ末尾に足される）
4. 常駐プロセスを systemd サービス（`<RELAY_NAME>-discovery`）として設置・起動する（ユニットの原本は他のサービスと同じく `$BASE/systemd/`）
5. ウォッチドッグ（第1層・第2層の両スクリプト）が discovery サービスも対象に含む形で描画されるので、再起動や /etc ロールバックからの復旧も他のサービスと同様に効く

自己申告が実際に出ているかは、公開 NIP-11 に `"self"` と `"pubkey"` が入っていることと、リレーに kind 30166 イベントが5分ごとに届いていることで確認できます（setup.sh の検証ステップでも `self` / `pubkey` の有無をチェックします）。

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
