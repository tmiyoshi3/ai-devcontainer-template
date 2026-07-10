# DevContainer (Podman-in-Podman)

ローカルPCのファイルシステムから隔離された開発環境。ホストのPodmanソケットをマウントしないため、DevContainer内からホストのファイルにアクセスする手段がない(わけじゃないだろうけどできる限り最小化)。  
起動したDevContainer内でpodman-in-podmanを利用でき、claude code(GCP Vertex経由)、playwright MCPの準備が整っている(つもり)。  

## 前提条件

- [Podman](https://podman.io/) がインストール済み (v5.0+推奨)
- VS Code + [Dev Containers 拡張機能](https://marketplace.visualstudio.com/items?itemName=ms-vscode-remote.remote-containers)
- VS Code の設定で `dev.containers.dockerPath` を `podman` に変更
- [Google Cloud CLI](https://cloud.google.com/sdk/docs/install) がインストール済みで、以下の認証が完了していること（Claude Code を Vertex AI 経由で使用するため）:
  ```bash
  gcloud init
  gcloud auth application-default login
  ```

  環境変数に以下が必要  
  ```
  GCLOUD_QUOTA_PROJECT=*1
  ANTHROPIC_VERTEX_PROJECT_ID=*2
```
*1 gcloud auth application-default set-quota-project <ここに指定した値>  
*2 claude code設定手順で設定する環境変数


## 使い方

1. プロジェクトを VS Code で開く
2. コマンドパレット (`Cmd+Shift+P`) → **Dev Containers: Reopen in Container**
3. DevContainer 内のターミナルでコンテナを操作:

```bash
# Podman の動作確認
podman run --rm docker.io/library/busybox echo "OK"

# アプリコンテナのビルド・起動
podman build -t my-app -f Containerfile .
podman run -d -p 8080:80 my-app

# nginx を起動する例
podman run -d -p 8080:80 docker.io/library/nginx

# compose を使う場合
podman-compose up -d
```

## ファイル構成

```
.devcontainer/
  Containerfile             # DevContainerイメージのビルド定義
  devcontainer.json         # DevContainer設定 (runArgs等)
  containers.conf           # 内部Podmanのシステムレベル設定
  podman-containers.conf    # 内部Podmanのユーザーレベル設定
  storage.conf              # 内部Podmanのストレージ設定
```

## 構成の解説

### なぜこの構成が必要か

macOS上のPodman Desktop (podman machine) でDevContainerを起動し、その中でさらにPodmanを動かす
「Podman-in-Podman」構成では、以下の問題が発生する:

#### 基本的な Podman-in-Podman の問題

| エラー | 原因 | 解決策 | 設定場所 |
|--------|------|--------|----------|
| `newuidmap: write to uid_map failed: Operation not permitted` | newuidmapにsetuidビットがない | `chmod u+s` + `shadow-utils`の再インストール | Containerfile |
| `newuidmap: write to uid_map failed: Invalid argument` | subuid/subgidの範囲が重複 | UID 10000開始の重複しない範囲を設定 | Containerfile |
| `unlinkat: operation not permitted` | overlay-on-overlayがカーネルに拒否される | fuse-overlayfsを使用 | storage.conf |
| `pasta failed: Failed to open() /dev/net/tun` | pastaが必要とする/dev/net/tunがない | slirp4netnsをデフォルトに変更 | Containerfile (containers.conf) |

#### containers.conf の自動修正（Containerfile で実行）

**すべてのプロジェクトで自動適用される設定**:

```bash
# Containerfile 24-29行目
RUN sed -i \
      -e '/\/proc:\/proc/d' \          # /proc:/proc を削除（Oracle対応）
      -e '/^volumes = \[/d' \           # volumes = [ を削除（Oracle対応）
      -e '/^\]/d' \                     # ] を削除（Oracle対応）
      -e '/^default_sysctls = \[\]/a netns = "slirp4netns"\nutsns = "private"' \
      /home/podman/.config/containers/containers.conf
```

この修正により、`/home/podman/.config/containers/containers.conf` は以下のようになる:

```ini
[containers]
default_sysctls = []
netns = "slirp4netns"    # Podman-in-Podman で必須
utsns = "private"        # Oracle 対応（Oracleを使わない場合も害はない）
```

**なぜこの設定が必要か**:
- `netns = "slirp4netns"`: `/dev/net/tun` なしでネットワークを動作させる（Podman-in-Podman必須）
- `utsns = "private"`: 各コンテナに固有のホスト名を付与（Oracle等のDB接続に必要）
- `/proc:/proc` の削除: 各コンテナに専用procfsをマウント（Oracle等のDB起動に必要）

**注**: この設定はContainerfileで自動適用されるため、Oracle を使わないプロジェクトでも適用されます。Oracleを使わない場合は害はありませんが、不要な設定を避けたい場合は該当行を削除してください。

#### Oracle Database 固有の追加問題

上記の containers.conf 修正に加えて、Oracle Database Free 23c を内部コンテナで動かす場合は、さらに以下が必要:

| エラー | 原因 | 解決策 | 設定場所 |
|--------|------|--------|----------|
| **procfs マウント失敗** | Podmanがセキュリティのため `/proc/acpi`, `/proc/kcore` 等にダミーtmpfsをマウント。カーネルはマスクされたprocfs上への新しいprocfsマウントを拒否 | `--security-opt=unmask=/proc/*` で `/proc` のマスクを解除 | devcontainer.json (runArgs) |

**詳細**: [Oracle on rootless Podman-in-Podman調査レポート](../research/oracle-pip-investigation-report.md)

### ストレージドライバ

**overlay + fuse-overlayfs** を使用。

- `vfs`: 各レイヤーの完全コピーが必要で非常に遅い
- `native overlay`: カーネルのoverlayだがネストされたコンテナではoverlay-on-overlayが拒否される
- `overlay + fuse-overlayfs`: FUSE経由のユーザー空間overlay実装。COW (Copy-on-Write) をサポートし、vfsより大幅に高速

### ネットワークモード

**slirp4netns** を使用 (containers.confで設定)。

- `pasta` (Podman 5.xのデフォルト): `/dev/net/tun`が必要だがネストコンテナ内では利用不可
- `slirp4netns`: `/dev/net/tun`不要。TAP deviceをユーザー空間で作成しネットワーク変換を行う
- `host`: 分離なしだが最も確実 (必要に応じて`--network host`で個別に使用可能)

### devcontainer.json の runArgs

#### 基本構成（Podman-in-Podman に必須）

```json
"runArgs": [
  "--device=/dev/fuse",
  "--device=/dev/net/tun",
  "--security-opt=label=disable",
  "--cap-add=NET_ADMIN",
  "--cap-add=SYS_ADMIN"
]
```

| 引数 | 目的 | 必須度 |
|------|------|--------|
| `--device=/dev/fuse` | fuse-overlayfsが必要とするFUSEデバイスを提供 | 必須（ストレージドライバ） |
| `--device=/dev/net/tun` | ネットワーク機能用（slirp4netns使用時は実際には不要だが互換性のため残存） | 推奨 |
| `--security-opt=label=disable` | SELinuxラベル分離を無効化（マウント操作に必要） | 必須 |
| `--cap-add=NET_ADMIN` | ネットワーク操作に必要 | 必須 |
| `--cap-add=SYS_ADMIN` | 内部Podmanがファイルシステムをマウントするために必要 | 必須 |

**重要**: `--privileged` は使用していません。必要最小限の権限のみを付与しています。

#### Oracle Database 対応（オプション）

Oracle Database Free 23c 等のデータベースを内部コンテナで動かす場合は、以下を**追加**:

```json
"runArgs": [
  "--device=/dev/fuse",
  "--device=/dev/net/tun",
  "--security-opt=label=disable",
  "--cap-add=NET_ADMIN",
  "--cap-add=SYS_ADMIN",
  "--security-opt=unmask=/proc/*"  // ← Oracle用に追加
]
```

| 引数 | 目的 | 対象 |
|------|------|------|
| `--security-opt=unmask=/proc/*` | 内部コンテナが新しいprocfsをマウント可能にする | Oracle, PostgreSQL等のDB |

**なぜ必要か**: 
- Podmanはデフォルトでセキュリティのため `/proc/acpi`, `/proc/kcore`, `/proc/keys` 等にダミーtmpfsをマウント
- このマスクがあると、カーネルが内部コンテナによる新しいprocfsのマウントを拒否
- Oracle等のデータベースはprocfsの情報（`/proc/$$/stat` 等）にアクセスする必要がある

この設定により、内部コンテナが独自のprocfsをマウントでき、PID namespaceを正しく分離したままデータベースを起動できます。

**Oracleを使わない場合**: この行を削除してください。より厳格なセキュリティが維持されます。

### devcontainer.json の forwardPorts

```json
"forwardPorts": [3200, 11521]
```

内部コンテナで起動したサービスのポートをホストに転送する設定です。

**通常は自動検出される**: VS Code の Dev Containers 拡張機能は、コンテナ内でリッスンしているポートを自動検出し、ポートフォワーディングを提案します。

**明示的な設定が必要な場合**:
- 自動検出が不安定な場合（環境によって検出されたりされなかったりする）
- 起動時に必ず転送したいポートがある場合
- 特定のポートを常に同じ番号で転送したい場合

このプロジェクトでは以下のポートを明示的に設定:
- `3200`: Web アプリケーション（Node.js サーバー）
- `11521`: Oracle Database リスナー

**ポートの確認方法**:
```bash
# 内部コンテナで動作しているサービスのポートを確認
podman port <コンテナ名>

# 例: Oracle のポート確認
podman port ai-devcontainer-template_oracle_1
# 1521/tcp -> 0.0.0.0:11521
```

VS Code の「ポート」タブで転送状態を確認・管理できます。

## 別プロジェクトへの導入

`.devcontainer/` ディレクトリごとコピーすればそのまま使える。プロジェクト固有のツール（Node.js、Python 等）が必要な場合は `Containerfile` の `dnf install` に追加する。

## トラブルシューティング

### ストレージドライバの確認
```bash
podman info --format '{{.Store.GraphDriverName}}'
# 期待値: overlay
```

### ネットワークモードの確認
```bash
podman info --format '{{.Host.NetworkBackend}}'
```

### ストレージのリセット
```bash
podman system reset --force
```

### fuse-overlayfsが遅い場合 (大量ファイルのCOPY)
storage.conf の `driver` を `"vfs"` に変更し、`[storage.options.overlay]` セクションをコメントアウト。

## セキュリティ上のポイント

- ホストのPodmanソケットをマウントしていない → ホストファイルシステムへの脱出不可
- プロジェクトディレクトリのみマウントされる
- DevContainer内のPodmanはrootlessで動作
- `podman-compose` で複数コンテナを起動してもすべてDevContainer内に閉じる
- **`--privileged` は使用せず、必要最小限の権限のみ付与**
  - capability: `SYS_ADMIN`, `NET_ADMIN` のみ
  - デバイス: `/dev/fuse`, `/dev/net/tun` のみ
  - セキュリティオプション: SELinuxラベル分離の無効化、`/proc` マスクの解除のみ
  - seccompフィルタは有効（`unconfined` にしない）

## 参考資料

- [Red Hat: How to use Podman inside of a container](https://www.redhat.com/en/blog/podman-inside-container)
- [Podman Desktop: Build & run in a DevContainer](https://podman-desktop.io/blog/develop-using-devcontainer)
- [Official Podman stable image source](https://github.com/containers/image_build/tree/main/podman)
- [Podman rootless networking](https://www.redhat.com/en/blog/container-networking-podman)
- [Podman rootless overlay support](https://www.redhat.com/en/blog/podman-rootless-overlay)
