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

## 必要な対応

Podman-in-Podman 環境で Oracle を動かすために対処した問題を、発生順に記載する。

---

### 問題1: Oracle コンテナが起動直後に終了する（ORA-12547）

**事象:**
`podman compose up` で Oracle コンテナが `Exited (1)` で即座に終了。
ログには `ORA-12547: TNS:lost contact` が出力される。

**原因:**
rootless Podman-in-Podman では、内部コンテナの `/proc` が親コンテナ（DevContainer）の PID namespace のエントリを表示する。
Oracle バイナリは起動直後に `/proc/<自分のPID>/stat` を読もうとするが、自分の PID namespace で割り当てられた PID（例: 8）は親の `/proc` に存在しないため ENOENT が返り、Oracle は終了する。

通常の Podman では、新しい PID namespace の作成と同時に `/proc` も正しくマウントされるため、この問題は起きない。
Podman-in-Podman では rootless の制約（user namespace 内では `/proc` の再マウント不可）により、親の `/proc` がそのまま継承される。

**対策（3つセットで必要）:**

compose.yaml:
```yaml
pid: host
```

起動コマンド:
```bash
podman-compose --podman-run-args="--cgroups=no-conmon" --in-pod=false up -d
```

**なぜこの対策で改善するか:**
- `pid: host`: PID namespace を親（DevContainer）と共有する。Oracle のプロセスは親の namespace で PID が割り当てられるため、`/proc/<PID>/stat` が正しく見つかる
- `--cgroups=no-conmon`: `pid: host` は cgroup が未作成のコンテナでのみ使用可能。podman-compose はデフォルトで conmon プロセスが cgroup を作成するため、`no-conmon` で省略する必要がある。`disabled` や `split` は試したがエラーになった（「試してダメだったこと」参照）
- `--in-pod=false`: podman-compose はデフォルトで全サービスを1つの Pod にまとめるが、Pod は独自の PID namespace を持つため `pid: host` と競合する。Pod モードを無効化して回避する

---

### 問題2: Oracle が権限不足で起動に失敗する（Operation not permitted / ORA-27102）

**事象:**
問題1を解決後も Oracle が "Operation not permitted" や "ORA-27102: out of memory"（メモリは十分にある）で起動に失敗する。

**原因:**
Oracle は起動時に共有メモリセグメント（SGA）の作成、セマフォ操作、プロセス優先度の変更など、特殊なシステムコールを発行する。
Podman-in-Podman では以下の二重の制約でこれらがブロックされる:

1. **seccomp の二重フィルタ**: DevContainer（親）と Oracle コンテナ（子）の両方に seccomp フィルタが適用され、通常の Podman（1段階）より多くのシステムコール（`shmget`, `shmat`, `semget` 等）が拒否される
2. **capability の擬似化**: rootless Podman の user namespace 内では `CAP_SYS_ADMIN` は「その namespace 内でのみ有効な擬似的な権限」であり、実際のカーネルリソース操作には不十分

通常の root Podman では、1段階の seccomp フィルタと実効性のある `CAP_SYS_ADMIN` で動作する。

**対策（3つセットで必要）:**

devcontainer.json:
```json
"runArgs": [
  "--security-opt=seccomp=unconfined"
]
```

compose.yaml:
```yaml
security_opt:
  - seccomp=unconfined
cap_add:
  - SYS_ADMIN
```

**なぜこの対策で改善するか:**
- `seccomp=unconfined`（devcontainer.json）: 親コンテナ（DevContainer）の seccomp 制約を解除する。これがないと、子コンテナ側で `seccomp=unconfined` を指定しても、親の制約で `podman run` コマンド自体のシステムコール（`clone`, `unshare`, `mount` 等）がブロックされる
- `seccomp=unconfined`（compose.yaml）: Oracle コンテナ自体の seccomp 制約を解除する。Oracle が必要とするシステムコールがブロックされなくなる
- `SYS_ADMIN`: Oracle が SGA の共有メモリセグメントを作成するために必要な capability を付与する。rootless 環境では擬似権限だが、`seccomp=unconfined` との組み合わせで動作する

**セキュリティ注意:** 本番環境では適切な seccomp プロファイルをカスタマイズする方が望ましい。

---

### 問題3: メモリロックの警告

**事象:**
Oracle 起動時に以下の警告が表示される:
```
Per process system memlock (soft) limit = 8192K
WARNING: Low limit on per process locked memory may cause startup problems
```
起動自体は可能だが、性能に影響する可能性がある。

**原因:**
Oracle は SGA（約1.5GB）を物理メモリにロックして性能を確保したいが、デフォルトの ulimit では 8192KB（約8MB）しかロックできない。
ulimit はプロセスツリーを通じて継承され、子プロセスは親の制約を超えられない。
通常の Podman ではホスト側で調整可能だが、Podman-in-Podman では DevContainer の ulimit が上限となり、Oracle コンテナはそれを超えられない。

**対策:**

devcontainer.json:
```json
"runArgs": [
  "--ulimit=memlock=-1:-1"
]
```

**なぜこの対策で改善するか:**
DevContainer 自体のメモリロック上限を無制限（-1）に設定することで、内部の Oracle コンテナが必要なだけメモリをロックできるようになる。
実際には rootless 環境の権限の問題で完全なロックはできないが、警告は解消され、起動も安定する。

**注意:** DevContainer の Rebuild が必要。

---

### 問題4: リスナーにサービスが登録されない

**事象:**
Oracle コンテナは正常に起動（healthcheck も通過）するが、リスナーに FREEPDB1 サービスが登録されず、外部からの DB 接続が失敗する。
Web アプリが DB 接続を 30 回リトライして失敗し、`Exited (1)` で終了する。

```
lsnrctl status → "The listener supports no services"
```

**原因:**
通常の環境では PMON プロセスがリスナーにサービスを自動登録する。
しかし `pid: host` により PID namespace を親と共有すると、コンテナの hostname とリスナーの listen アドレスにずれが生じ、`local_listener` パラメータが未設定のまま PMON の自動登録が正常に動作しない。
`SCOPE=MEMORY` で設定するため、コンテナを再起動するたびに設定が消える。

**対策（起動後に毎回実行）:**

```bash
podman exec ai-devcontainer-template_oracle_1 bash -c "
sqlplus -s / as sysdba <<'EOSQL'
ALTER SYSTEM SET local_listener='(ADDRESS=(PROTOCOL=TCP)(HOST=0.0.0.0)(PORT=1521))' SCOPE=MEMORY;
ALTER SYSTEM REGISTER;
EXIT;
EOSQL
"
```

**なぜこの対策で改善するか:**
`local_listener` を明示的に設定し、`ALTER SYSTEM REGISTER` でリスナーへの登録を強制する。
`HOST=0.0.0.0` を指定することで、hostname のずれに依存せず全インターフェースで listen するようになる。

**未解決:**
- `SCOPE=MEMORY` のため再起動のたびに再実行が必要
- Web アプリがリスナー登録前に起動するとリトライ上限に達して終了する
- 将来的には healthcheck 通過後に自動実行するスクリプト、または entrypoint ラッパーでの対応が望ましい

---

### 問題5: コンテナ停止時にプロセスと共有メモリが残存する

**事象:**
`podman-compose down` 後、Oracle の子プロセス（db_pmon, db_smon, tnslsnr 等）が残存する。
次回起動時に `ORA-01081: cannot start already-running ORACLE` エラーが発生し、Oracle が起動しない。

**原因:**
`pid: host`（問題1の対策）の副作用。Oracle のプロセスが DevContainer の PID namespace で動作するため、コンテナを停止・削除してもプロセスが親側に残る。
また Oracle が作成する共有メモリファイル（`/dev/shm/ora_*`）のオーナーは uid 54322（コンテナ内の oracle ユーザー）であり、DevContainer のユーザー（uid 1000）では権限不足で通常の `rm` では削除できない。

**対策（停止後に毎回実行）:**

```bash
# 1. コンテナを強制削除
podman rm -f ai-devcontainer-template_oracle_1 ai-devcontainer-template_web_1 2>/dev/null

# 2. Oracle プロセスを kill (uid 54322 = oracle ユーザー)
#    ゾンビ (Z) プロセスは kill できないが、実体がないため無害
for pid in $(find /proc -maxdepth 1 -name '[0-9]*' -type d 2>/dev/null); do
    uid=$(grep "^Uid:" "$pid/status" 2>/dev/null | awk '{print $2}')
    if [ "$uid" = "54322" ]; then
        kill -9 "$(basename $pid)" 2>/dev/null
    fi
done

# 3. 共有メモリを解放（podman unshare が必要）
for id in $(ipcs -m 2>/dev/null | awk '/54322/{print $2}'); do
    ipcrm -m "$id" 2>/dev/null
done
podman unshare rm -f /dev/shm/ora_* 2>/dev/null
podman unshare rm -rf /dev/shm/orahpatch_* 2>/dev/null
```

**なぜこの対策で改善するか:**
- `kill -9` で実行中の Oracle プロセスを強制終了し、SGA の参照を解放する
- `podman unshare rm` で rootless Podman の user namespace に入ることで、uid 54322 のファイルに対する操作権限を取得し、共有メモリファイルを削除できる。通常の `rm -f` では uid 1000 → uid 54322 のファイルは権限不足で削除できない

**未解決:**
- 手動クリーンアップが必要（将来的には podman-compose のフックスクリプトまたは DevContainer の `postStopCommand` で自動化したい）

---

### 問題6: ボリュームデータの互換性

**事象:**
古いボリュームデータが残っている状態で新しいコンテナを作ると、「Break signaled」で即終了する。

**原因:**
Oracle のデータファイル形式がバージョン間で互換性がない場合、起動時の整合性チェックで失敗する。

**対策:**

```bash
podman volume rm ai-devcontainer-template_oracle-data
```

**なぜこの対策で改善するか:**
ボリュームを削除することで、次回起動時に Oracle が初期化処理（データベース作成）を最初からやり直す。初期化には 1-2 分かかる。

## 参考リンク

- [gvenzl/oci-oracle-xe #246 - Running Oracle as child container in podman](https://github.com/gvenzl/oci-oracle-xe/issues/246)
- [Gerald on IT - Running Oracle Database Free on Raspberry Pi 5](https://www.geraldonit.com/running-oracle-database-free-on-raspberry-pi-5-via-podman/)
- [DBAKevlar - Oracle 23ai Free Docker ORA-12547](https://dbakevlar.com/2024/05/oracle-23ai-free-docker-ora-12547-make-file-issue/)
