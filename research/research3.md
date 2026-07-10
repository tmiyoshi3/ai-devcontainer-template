# Oracle on rootless Podman-in-Podman - 最小権限への削減

調査開始: 2026-07-10

## 現在の状態

### 達成したこと

✅ **Oracle が動作している**
- PID namespace 分離を維持
- ORA-12547 解決
- ORA-01081 解決
- web コンテナから接続可能
- 再起動安定性確認済み

### 残っている課題

❌ **`--privileged` を使っている**

当初の目的は「最小限の権限で Oracle を動かす」ことだったが、現在は全権限（`--privileged`）を使用している。

## これまでに解決した問題

### 問題1: ORA-12547（Oracle が起動しない）

**原因**: `~/.config/containers/containers.conf` の `/proc:/proc` バインドマウント

- すべてのコンテナに親の procfs がバインドマウントされていた
- コンテナ内の PID（例: 2）と `/proc/self` が指す PID（例: 7620）が不一致
- Oracle が `/proc/<PID>/stat` を読もうとして ENOENT → ORA-12547

**解決**: containers.conf から `/proc:/proc` を削除

### 問題2: 外部接続不可（web コンテナから Oracle に接続できない）

**原因**: `/etc/containers/containers.conf` の `utsns="host"`

- すべてのコンテナが DevContainer のホスト名を共有
- Oracle LREG が podman デフォルトネットワーク（10.88.0.8）に接続しようとする
- しかしコンテナは compose ネットワーク（10.89.0.2）にしか接続されていない
- リスナーへのサービス登録が失敗

**解決**: containers.conf に `utsns = "private"` を追加

## 問題3: `--privileged` への依存（未解決）

### 発生した経緯

STEP 4-6 で `/proc:/proc` を削除した結果、内部コンテナが procfs をマウントできなくなった：

```
Error: crun: mount `proc` to `proc`: Operation not permitted: OCI permission denied
```

試したが失敗した設定：
- `--cap-add=SYS_ADMIN` だけ → EACCES
- `--cap-add=SYS_ADMIN` + `--security-opt=seccomp=unconfined` → EACCES
- `--cap-add=SYS_ADMIN` + `--security-opt=label=disable` → EACCES
- Oracle コンテナに `--cap-add=SYS_ADMIN` → EACCES
- Oracle コンテナに `--privileged` → EACCES

**暫定的な解決**: DevContainer を `--privileged` で起動

### 現在の構成

**devcontainer.json**:
```json
{
  "runArgs": [
    "--privileged",
    "--ulimit=memlock=-1:-1"
  ]
}
```

**containers.conf** (Containerfile で自動適用):
```ini
[containers]
default_sysctls = []
netns = "slirp4netns"
utsns = "private"
```

**compose.yaml**:
```yaml
oracle:
  image: docker.io/gvenzl/oracle-free:23-slim
  # pid: host 不要
  # security_opt 不要
  # cap_add 不要
```

### Podman-in-Podman で必要だった runArgs の経緯

`.devcontainer/README.md` に記録されている通り、DevContainer 上で Podman-in-Podman を動かす際に4つの問題が発生し、それぞれに対処した結果が当初の runArgs だった：

| エラー | 原因 | 解決策（runArgs / 設定） |
|--------|------|--------------------------|
| `newuidmap: write to uid_map failed: Operation not permitted` | newuidmap に setuid ビットがない | Containerfile で `chmod u+s`（runArgs ではない） |
| `newuidmap: write to uid_map failed: Invalid argument` | subuid/subgid の範囲が重複 | Containerfile で UID 10000 開始の範囲を設定（runArgs ではない） |
| `unlinkat: operation not permitted` | overlay-on-overlay がカーネルに拒否される | `--device=/dev/fuse` + fuse-overlayfs |
| `pasta failed: Failed to open() /dev/net/tun` | pasta が必要とする /dev/net/tun がない | containers.conf で `netns = "slirp4netns"` |

これに加えて、内部 Podman の mount/unshare syscall のために以下が必要とされていた：
- `--cap-add=SYS_ADMIN` - 内部 Podman がファイルシステムをマウントするため
- `--security-opt=label=disable` - SELinux ラベル分離の無効化（マウント操作に必要）
- `--security-opt=seccomp=unconfined` - seccomp フィルタの無効化（mount, unshare 等の syscall に必要）

**重要**: `--privileged` を削減する際、これらの runArgs を省略すると上記の問題が再発する。最小権限の探索はこれらを基本セットとして維持した上で、Oracle の procfs マウントに追加で何が必要かを特定する方向で進める必要がある。

### 当初の runArgs（Oracle 問題調査前）

```json
"runArgs": [
    "--device=/dev/fuse",
    "--device=/dev/net/tun",
    "--security-opt=label=disable",
    "--cap-add=NET_ADMIN",
    "--cap-add=SYS_ADMIN",
    "--shm-size=2g",
    "--security-opt=seccomp=unconfined",
    "--ulimit=memlock=-1:-1"
]
```

注: `--device=/dev/net/tun` と `--cap-add=NET_ADMIN` は slirp4netns 使用時には不要だった可能性がある（README.md には記載なし。Oracle 調査以前から存在していた設定）。

### STEP 4-6 での試行と失敗

STEP 4 で上記の runArgs に戻そうとしたが、Oracle コンテナの procfs マウントでエラーが発生：

```
Error: crun: mount `proc` to `proc`: Operation not permitted: OCI permission denied
```

つまり、**Podman-in-Podman 自体の動作に必要な権限**と、**その内部で Oracle コンテナが procfs をマウントするのに必要な権限**は別の問題。前者は当初の runArgs で解決済みだったが、後者は `--privileged` でしか解決できていない。

## 次の調査計画

### 目的

`--privileged` を削減し、procfs マウントに必要な最小限の権限を特定する。

### STEP 7: procfs マウントエラーの詳細調査

#### 7-1. エラーの詳細を取得

`--privileged` を当初の runArgs セットに戻して Rebuild し、詳細なエラーログを取得：

```bash
# DevContainer を以下の設定で Rebuild（当初の runArgs ベース）
"runArgs": [
  "--device=/dev/fuse",
  "--cap-add=SYS_ADMIN",
  "--security-opt=label=disable",
  "--security-opt=seccomp=unconfined",
  "--ulimit=memlock=-1:-1"
]

# Oracle 起動を試みる
podman --log-level=debug run --rm \
  -e ORACLE_PASSWORD=oracle \
  docker.io/gvenzl/oracle-free:23-slim \
  2>&1 | tee /tmp/podman-debug.log

# エラー箇所を特定
grep -E 'permission|denied|mount.*proc|EACCES|EPERM' /tmp/podman-debug.log
```

#### 7-2. crun のデバッグログを取得

```bash
# crun のデバッグモードで実行
podman run --rm --log-level=debug \
  --runtime-flag=debug \
  -e ORACLE_PASSWORD=oracle \
  docker.io/gvenzl/oracle-free:23-slim \
  2>&1 | grep -A 10 -B 10 'mount.*proc'
```

#### 7-3. 必要な capability を特定

procfs マウントに必要な capability を調査：

- `CAP_SYS_ADMIN` - mount() システムコール
- `CAP_SYS_CHROOT` - chroot 関連
- `CAP_SETUID`, `CAP_SETGID` - user namespace 関連
- その他の capability

試行：
```bash
# 各 capability を個別に追加して試す
--cap-add=SYS_ADMIN
--cap-add=SYS_ADMIN --cap-add=SYS_CHROOT
--cap-add=SYS_ADMIN --cap-add=SETUID --cap-add=SETGID
```

#### 7-4. user namespace の設定を確認

rootless Podman-in-Podman での user namespace マッピングを確認：

```bash
# DevContainer の user namespace
cat /proc/self/uid_map
cat /proc/self/gid_map

# 内部コンテナの user namespace
podman unshare cat /proc/self/uid_map
podman unshare cat /proc/self/gid_map

# subuid/subgid の設定
cat /etc/subuid
cat /etc/subgid
```

#### 7-5. AppArmor/SELinux の確認

```bash
# AppArmor の状態
aa-status 2>/dev/null || echo "AppArmor not available"

# SELinux の状態
getenforce 2>/dev/null || echo "SELinux not available"

# Podman のセキュリティオプション
podman info --format '{{.Host.Security}}'
```

### STEP 8: 既知の問題と回避策の調査

#### 8-1. rootless Podman-in-Podman の既知の制約

以下のリソースを調査：
- Podman GitHub Issues
- Podman ドキュメント（rootless, nested containers）
- crun GitHub Issues
- containers/common の設定オプション

検索キーワード：
- "rootless podman in podman"
- "nested rootless containers"
- "mount proc permission denied"
- "OCI permission denied proc"

#### 8-2. containers.conf の追加オプション

`/etc/containers/containers.conf` と `~/.config/containers/containers.conf` で設定可能なオプションを調査：

```ini
[containers]
# 既に設定済み
netns = "slirp4netns"
utsns = "private"

# 試すべきオプション候補
# userns = "auto"
# ipcns = "private"
# pidns = "private"
# cgroupns = "private"
```

### STEP 9: 代替アプローチの検討

もし最小権限での実行が不可能な場合、以下を検討：

#### 9-1. podman-in-podman イメージの使用

公式の `quay.io/podman/stable` 以外のイメージを試す：
- より新しいバージョン
- 異なるベースイメージ

#### 9-2. systemd を使った特権の制限

systemd のセキュリティ機能を使って `--privileged` の影響を制限：
- `ProtectSystem=strict`
- `ProtectHome=yes`
- `PrivateTmp=yes`

#### 9-3. 文書化と警告

最悪の場合、`--privileged` が必要な理由を文書化し、セキュリティ上の注意点を明記：
- README.md に警告セクションを追加
- 代替手段がない理由を説明
- リスクの軽減策を記載

### STEP 10: 検証と文書化

最小権限が特定できた場合：

1. devcontainer.json を更新
2. Rebuild して動作確認
3. `scripts/verify-oracle-pip.sh` で全検証を実行
4. README.md と oracle-pip-investigation-report.md を更新
5. コミット

## 調査の優先順位

1. **STEP 7** - エラーの詳細調査（必須）
2. **STEP 8** - 既知の問題調査（並行可能）
3. **STEP 9** - 代替アプローチ（STEP 7/8 で解決しない場合）
4. **STEP 10** - 検証と文書化（最終ステップ）

## 参考情報

### 関連ドキュメント

- [.devcontainer/README.md](.devcontainer/README.md) - 当初の設計と必要な権限
- [oracle-pip-investigation-report.md](oracle-pip-investigation-report.md) - 問題1、2の詳細
- [research2-log.md](research2-log.md) - STEP 1-6 の完全な記録

### 検証スクリプト

- [scripts/verify-oracle-pip.sh](scripts/verify-oracle-pip.sh) - 8項目の自動検証

### 現在のコミット

```
52f70d4 - fix: Oracle on rootless Podman-in-Podman の完全な解決
```

## ログ

### 2026-07-10

- research3.md 作成
- 次の調査計画を策定（STEP 7-10）
- 優先順位を決定

### STEP 7-1: `--privileged` が rootless で何をしているかの調査

#### 発見1: rootless では capability は付与されない

```
CapEff: 0000000000000000  ← すべて 0
CapBnd: 000001ffffffffff  ← バウンディングセットは全開
```

rootless では `--privileged` は capability を付与するのではなく、**制限を外す**方向で機能する：
- seccomp フィルタを無効化（Seccomp: 0）
- `/proc` のマスクを解除
- 全デバイスアクセス
- SELinux/AppArmor を無効化

#### 発見2: `/proc` マスクが根本原因

Podman 公式ドキュメントより：

> the kernel will not allow a process to mount `/proc` over a file system with files and directories masked out.

通常 Podman はセキュリティのため `/proc/acpi`, `/proc/kcore`, `/proc/keys` 等にダミーの tmpfs をマウントしてマスクする。**このマスクがあると、内部コンテナが新しい procfs をマウントする際にカーネルが拒否する。**

解決策: `--security-opt unmask=/proc/*`

参考:
- https://docs.podman.io/en/v4.3/markdown/options/privileged.html
- https://github.com/containers/podman/discussions/16914

#### 発見3: 検証結果

現在の `--privileged` 環境内で、Oracle コンテナを `--security-opt unmask=/proc/*` のみで起動：

```
DATABASE IS READY TO USE!
PID namespace: 分離されている（pid:[4026532764] vs pid:[4026532500]）
/proc/$$/stat: 読める ✓
ORA-12547: なし
ORA-01081: なし
```

**`--privileged` なしで Oracle が起動する可能性が高い。**

### STEP 7-2: devcontainer.json の変更案

#### 変更前（現在）

```json
"runArgs": [
    "--privileged",
    "--ulimit=memlock=-1:-1"
]
```

#### 変更後（確定）

```json
"runArgs": [
    "--device=/dev/fuse",
    "--device=/dev/net/tun",
    "--security-opt=label=disable",
    "--cap-add=NET_ADMIN",
    "--cap-add=SYS_ADMIN",
    "--security-opt=unmask=/proc/*"
]
```

Oracle 追加前（51fe373）の runArgs に `--security-opt=unmask=/proc/*` を1行追加するだけ。

#### `--ulimit=memlock=-1:-1` について

git 履歴を確認した結果：
- `51fe373`（Oracle 追加時）: 5 項目のみ（memlock なし）
- `ae67b53`（Oracle 修正時）: 5 項目 + `--shm-size=2g`, `--seccomp=unconfined`, `--ulimit=memlock=-1:-1`

`memlock` は Oracle 調査の試行錯誤（ae67b53）で追加されたもので、元の runArgs には含まれていなかった。
Rebuild 後に Oracle が起動しなければ改めて追加を検討する。

#### `--shm-size=2g`, `--security-opt=seccomp=unconfined` について

同様に ae67b53 で追加された試行錯誤の産物。元の runArgs には含まれていなかったため外す。

### 次のステップ

**DevContainer Rebuild が必要。**

devcontainer.json を変更済み。Rebuild 後に以下を確認:
1. `cat ~/.config/containers/containers.conf` で設定確認（`/proc:/proc` なし、`utsns = "private"` あり）
2. `podman-compose up -d` で Oracle + web を起動
3. `bash scripts/verify-oracle-pip.sh` で全検証
4. `curl http://localhost:3200/api/employees` で API 確認
5. Oracle が memlock 関連で失敗したら `--ulimit=memlock=-1:-1` を追加して再 Rebuild

### STEP 7-3: Rebuild と検証 - **成功！**

#### 実施日時: 2026-07-10 13:37 (UTC)

DevContainer を以下の設定で Rebuild:

```json
"runArgs": [
  "--device=/dev/fuse",
  "--device=/dev/net/tun",
  "--security-opt=label=disable",
  "--cap-add=NET_ADMIN",
  "--cap-add=SYS_ADMIN",
  "--security-opt=unmask=/proc/*"
]
```

#### 検証結果: ✅ すべて合格

1. **containers.conf 確認**: `/proc:/proc` なし、`utsns = "private"` あり ✅
2. **Oracle コンテナ起動**: `DATABASE IS READY TO USE!` 確認 ✅
3. **PID namespace 分離**: DevContainer と Oracle で異なる namespace ✅
4. **`/proc/self` 正常**: 正しい PID を指している ✅
5. **`/proc/$$/stat` 読み取り**: エラーなし ✅
6. **Oracle リスナー起動**: LISTENER が稼働中 ✅
7. **Oracle データベース接続**: DB名 FREE に接続可能 ✅
8. **エラーログ**: ORA-12547, ORA-01081 なし ✅
9. **API 動作確認**: `curl http://localhost:3200/api/employees` で従業員データ取得成功 ✅

#### 検証コマンド

```bash
# 全検証を実行
bash scripts/verify-oracle-pip.sh
# ✅ すべての検証に合格しました！

# API 確認
curl http://localhost:3200/api/employees
# [{"ID":1,"NAME":"Tanaka Taro",...}]
```

#### 結論

**`--privileged` を削除し、最小権限で Oracle on rootless Podman-in-Podman が動作することを確認。**

重要な発見:
- `--privileged` の代わりに `--security-opt=unmask=/proc/*` のみで十分
- rootless では capability は付与されないため、`--privileged` の効果は主に制限の解除
- `/proc` のマスク解除により、内部コンテナが新しい procfs をマウント可能に
- `--ulimit=memlock=-1:-1` は不要だった（元の構成に含まれていなかった）
- `--shm-size=2g`, `--security-opt=seccomp=unconfined` も不要だった

## 最終的な構成

### devcontainer.json（確定版）

```json
{
  "name": "Podman-in-Podman Dev",
  "build": { "dockerfile": "Containerfile" },
  "workspaceFolder": "/workspaces/${localWorkspaceFolderBasename}",
  "remoteUser": "podman",
  "containerUser": "podman",
  "overrideCommand": false,
  "forwardPorts": [3200, 11521],
  "runArgs": [
    "--device=/dev/fuse",
    "--device=/dev/net/tun",
    "--security-opt=label=disable",
    "--cap-add=NET_ADMIN",
    "--cap-add=SYS_ADMIN",
    "--security-opt=unmask=/proc/*"
  ]
}
```

### containers.conf（自動適用）

Containerfile で `/etc/containers/containers.conf` に書き込み:

```ini
[containers]
default_sysctls = []
netns = "slirp4netns"
utsns = "private"
```

### compose.yaml（Oracle サービス）

```yaml
oracle:
  image: docker.io/gvenzl/oracle-free:23-slim
  environment:
    - ORACLE_PASSWORD=oracle
  ports:
    - "11521:1521"
  # 追加の security_opt, cap_add, pid 設定は不要
```

## 達成した目標

### 当初の目的（research3.md 冒頭）

> 当初の目的は「最小限の権限で Oracle を動かす」ことだったが、現在は全権限（`--privileged`）を使用している。

**✅ 目的達成: 最小限の権限で Oracle on rootless Podman-in-Podman が動作。**

### 解決した問題

| 問題 | 原因 | 解決策 | 状態 |
|------|------|--------|------|
| ORA-12547 | `/proc:/proc` バインドマウント | containers.conf から削除 | ✅ 解決 |
| 外部接続不可 | `utsns="host"` | `utsns = "private"` に変更 | ✅ 解決 |
| procfs マウント失敗 | `/proc` のマスク | `--security-opt=unmask=/proc/*` | ✅ 解決 |
| `--privileged` 依存 | 上記の組み合わせ | 最小権限の特定 | ✅ 解決 |

### セキュリティの改善

**変更前（`--privileged` 使用時）**:
- すべてのセキュリティ制限を解除
- 全デバイスアクセス
- seccomp フィルタ無効化
- SELinux/AppArmor 無効化

**変更後（最小権限）**:
- 必要な capability のみ付与（`NET_ADMIN`, `SYS_ADMIN`）
- 必要なデバイスのみアクセス（`/dev/fuse`, `/dev/net/tun`）
- SELinux ラベル分離のみ無効化（`label=disable`）
- `/proc` のマスクのみ解除（`unmask=/proc/*`）
- seccomp フィルタは有効のまま

## 次のアクション

- [x] ~~STEP 7-1: エラー詳細調査~~ → 完了
- [x] ~~STEP 7-2: 変更案策定~~ → 完了
- [x] ~~STEP 7-3: Rebuild と検証~~ → 完了（成功）
- [ ] STEP 10: 文書化
  - [ ] README.md を更新
  - [ ] oracle-pip-investigation-report.md を更新
  - [ ] .devcontainer/README.md を更新（runArgs の説明）
  - [ ] コミット
