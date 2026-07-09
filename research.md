# Oracle Free on Podman-in-Podman DevContainer 調査記録

## 環境

```
Mac (ホスト, Apple Silicon)
  └─ Podman Machine (Fedora 43 VM, kernel 6.18.10-200.fc43.aarch64, ARM64)
       └─ DevContainer (Podman コンテナ)
            └─ Podman (Podman-in-Podman, rootless)
                 └─ Oracle コンテナ
```

- **RAM**: 8GB（MemTotal: 8098068 kB）、スワップなし
- **Oracleイメージ**: `docker.io/gvenzl/oracle-free:23-slim`（ARM64ネイティブ、23.26.2、ORACLE_HOME は `26ai`）
- **ページサイズ**: 4096（問題なし）

## 症状

`podman compose up -d` でOracleコンテナが `Exited (1)` で即座に終了する。
ログには `ORA-12547: TNS:lost contact` が出力される。

## 根本原因（確定）

### /proc の PID namespace 不整合

Podman-in-Podman (rootless) では、内部コンテナの `/proc` が DevContainer（親）の PID namespace のエントリを表示する。内部コンテナ独自の PID namespace で割り当てられた PID は `/proc` に存在しない。

**strace による証拠:**
```
# oracle バイナリ (PID 8) の最後のシステムコール
8     openat(AT_FDCWD, "/proc/8/stat", O_RDONLY) = -1 ENOENT (No such file or directory)
8     +++ exited with 0 +++
```

Oracle バイナリは起動直後に `/proc/<自分のPID>/stat` を読もうとする。PID namespace 不整合により ENOENT が返り、バイナリは `exit(0)` で正常終了する。これが sqlplus からは ORA-12547 (TNS:lost contact) として観測される。

**検証:**
```bash
# 内部コンテナで確認
$ echo "My PID: $$"
My PID: 1
$ ls /proc/ | head -5
1
10124      # ← DevContainer の PID
10132      # ← DevContainer の PID
10152
10160
$ bash -c 'echo PID=$BASHPID; cat /proc/$BASHPID/stat'
PID=10
cat: /proc/10/stat: No such file or directory  # ← PID 10 は /proc に存在しない
```

### なぜ /proc が不整合になるか

rootless Podman-in-Podman では:
1. 内部コンテナは新しい PID namespace を作成する
2. しかし procfs は親コンテナの mount namespace から継承される
3. procfs の再マウント (`mount -t proc proc /proc`) は user namespace の制約で不可能
4. 結果、/proc は親の PID namespace のエントリを表示し、内部コンテナの PID は見えない

## 解決策

### `--pid=host --cgroups=no-conmon`

PID namespace を DevContainer と共有することで /proc の不整合を回避する。

```bash
podman run -d --name oracle \
    --cgroups=no-conmon \
    --pid=host \
    --cap-add=SYS_ADMIN \
    --security-opt=seccomp=unconfined \
    -e ORACLE_PASSWORD=oracle \
    -p 11521:1521 \
    -v oracle-data:/opt/oracle/oradata \
    docker.io/gvenzl/oracle-free:23-slim
```

- `--pid=host`: PID namespace を親と共有。/proc のエントリが実際の PID と一致する
- `--cgroups=no-conmon`: `--pid=host` は cgroup 未作成のコンテナでのみ使用可能。`no-conmon` で conmon プロセスを省略し cgroup 作成をスキップ
- `--cap-add=SYS_ADMIN`: Oracle が必要とする capability
- `--security-opt=seccomp=unconfined`: syscall 制限を解除

### リスナー登録の問題

Oracle 起動後、リスナーにサービスが自動登録されない場合がある。手動で登録が必要:

```sql
ALTER SYSTEM SET local_listener='(ADDRESS=(PROTOCOL=TCP)(HOST=0.0.0.0)(PORT=1521))' SCOPE=MEMORY;
ALTER SYSTEM REGISTER;
```

### podman-compose での起動（解決済み）

`podman-compose` は compose YAML 仕様に `--cgroups` フィールドがないが、**`--podman-run-args` オプションで渡せる**ことが判明した。

```bash
podman-compose --podman-run-args="--cgroups=no-conmon" --in-pod=false up -d
```

- `--podman-run-args="--cgroups=no-conmon"`: compose 仕様にないオプションを podman run に直接渡す
- `--in-pod=false`: Pod モードを無効化（`pid: host` と競合するため必須）
- `pid: host` は compose.yaml の `pid: host` フィールドで指定可能

compose.yaml 側で必要な設定:
```yaml
oracle:
  image: docker.io/gvenzl/oracle-free:23-slim
  pid: host          # ← これが必要
  security_opt:
    - seccomp=unconfined
  cap_add:
    - SYS_ADMIN
```

**動作確認済み（2026-07-09）**: Oracle (healthy) + Web (port 3200) の両方が compose で起動し、Web → Oracle の接続成功を確認。

## devcontainer.json の設定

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

- `--shm-size=2g`: Oracle SGA 用の共有メモリ
- `--security-opt=seccomp=unconfined`: seccomp 制限解除（SYS_ADMIN だけでは不十分）
- `--ulimit=memlock=-1:-1`: Oracle が SGA をロックするために必要（要 Rebuild で反映）

## 起動時のワーニング（無害）

Oracle 起動成功時に以下のワーニングが出るが、動作に影響なし:

1. **memlock ワーニング**: `Per process system memlock (soft) limit = 8192K` — SGA のメモリロックができないが起動は可能
2. **ORA-29701**: Cluster Synchronization Service 未接続 — 非 RAC 環境では正常
3. **VKTM/LGWR priority**: プロセス優先度の変更失敗 — パフォーマンスに軽微な影響のみ

## ORACLE_HOME パスについて

`23-slim` イメージだが、ORACLE_HOME のパスは `/opt/oracle/product/26ai/dbhomeFree`。
イメージタグとディレクトリ名が一致しないが正常。バージョンは 23.26.2。

## 試してダメだったこと

### /proc 関連
| 試行 | 結果 | 理由 |
|------|------|------|
| `mount -t proc proc /proc` (root) | Permission denied | user namespace の制約 |
| `--pid=host` のみ | エラー | cgroup 未作成コンテナが必要 |
| `--cgroups=disabled --pid=host` | エラー | disabled でも同じ制約 |
| `--cgroups=split --pid=host` | エラー | cgroup mount が見つからない |
| `unshare --mount` + remount | Permission denied | 非 root では mount 不可 |

### メモリ・リソース関連
| 試行 | 結果 | 理由 |
|------|------|------|
| swapon (コンテナ内) | Operation not permitted | user namespace の制約 |
| overcommit_memory=1 | Permission denied | カーネルパラメータ変更不可 |
| overcommit_ratio 変更 | Permission denied | 同上 |
| zram | モジュール未ロード | modprobe 不可 |

### Oracle 設定関連
| 試行 | 結果 | 理由 |
|------|------|------|
| `--cap-add=SYS_ADMIN` のみ | ORA-12547 | /proc 問題が残る |
| `--cap-add=ALL` のみ | ORA-12547 | /proc 問題が残る |
| `--privileged` | OCI permission denied | rootless Podman では使用不可 |
| setuid ビット除去 | ORA-12547 | 根本原因ではない |
| `shm_size` (compose) | エラー | host IPC namespace と競合 |
| `--user=root` | ORA-12547 | /proc 問題は変わらない |

## 起動手順

### compose で起動（推奨）

```bash
# Oracle + Web を起動
podman-compose --podman-run-args="--cgroups=no-conmon" --in-pod=false up -d

# 停止
podman-compose --in-pod=false down

# 接続
sqlplus system/oracle@localhost:11521/FREEPDB1
```

### スクリプトで起動（Oracle 単体）

```bash
./scripts/start-oracle.sh
./scripts/stop-oracle.sh
sqlplus system/oracle@localhost:11521/FREEPDB1
```

## 既知の問題・未解決事項

### 1. リスナー自動登録

Oracle 起動後、リスナーにサービス（FREEPDB1）が自動登録されないことがある。
手動登録が必要（start-oracle.sh では自動実行している）:

```sql
ALTER SYSTEM SET local_listener='(ADDRESS=(PROTOCOL=TCP)(HOST=0.0.0.0)(PORT=1521))' SCOPE=MEMORY;
ALTER SYSTEM REGISTER;
```

compose で起動した場合も同じ問題が発生する。healthcheck が通った後にリスナー登録を
自動実行する仕組みが必要。対策案:
- compose.yaml にリスナー登録スクリプトを仕込む（entrypoint ラッパー等）
- healthcheck.sh 自体にリスナー登録を含める
- 起動後にホスト側から `podman exec` で登録する

### 2. コンテナ停止時のプロセス残存

`--pid=host` のため、Oracle の子プロセス（db_pmon, db_smon, tnslsnr 等）が
DevContainer の PID namespace で動作する。コンテナを stop/rm しても子プロセスが
残り、SGA 共有メモリ（約1.5GB）もアタッチされたまま残る。

次回起動時に `ORA-01081: cannot start already-running ORACLE` エラーの原因になる。

**停止時に必要なクリーンアップ:**
```bash
# Oracle プロセスを kill (uid 54322 = oracle ユーザー)
for pid in $(find /proc -maxdepth 1 -name '[0-9]*' -type d 2>/dev/null); do
    uid=$(cat "$pid/status" 2>/dev/null | grep "^Uid:" | awk '{print $2}')
    if [ "$uid" = "54322" ]; then
        kill -9 "$(basename $pid)" 2>/dev/null
    fi
done

# 共有メモリを解放
for id in $(ipcs -m 2>/dev/null | awk '/54322/{print $2}'); do
    ipcrm -m "$id" 2>/dev/null
done
rm -f /dev/shm/ora_* 2>/dev/null
rm -rf /dev/shm/orahpatch_* 2>/dev/null
```

stop-oracle.sh にこのクリーンアップを組み込む必要がある。

### 3. ボリュームデータの互換性

古いボリュームデータが残っている状態で新しいコンテナを作ると、
「Break signaled」で即終了する場合がある。
ボリュームを削除して再作成すれば解消する（初期化に1-2分かかる）:

```bash
podman volume rm oracle-data  # または ai-devcontainer-template_oracle-data
```

### 4. Mac ホストからのポートアクセス

compose で起動した場合、ポート 3200 / 11521 は DevContainer 内で listen するが、
Mac のブラウザからアクセスできない場合がある。

**原因**: VS Code のポートフォワーディングが rootlessport の listen を自動検出しない。

**対策**: devcontainer.json に `forwardPorts` を明示指定する（要リビルド）:
```json
"forwardPorts": [3200, 11521]
```
または VS Code の Ports タブから手動でフォワードする。

## 参考リンク

- [gvenzl/oci-oracle-xe #246 - Running Oracle as child container in podman](https://github.com/gvenzl/oci-oracle-xe/issues/246)
- [Gerald on IT - Running Oracle Database Free on Raspberry Pi 5](https://www.geraldonit.com/running-oracle-database-free-on-raspberry-pi-5-via-podman/)
- [DBAKevlar - Oracle 23ai Free Docker ORA-12547](https://dbakevlar.com/2024/05/oracle-23ai-free-docker-ora-12547-make-file-issue/)
