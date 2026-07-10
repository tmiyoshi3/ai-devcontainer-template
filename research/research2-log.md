# Oracle on rootless Podman-in-Podman 検証ログ

検証開始: 2026-07-10

## STEP 1: 現在の状態を実測する

### 1-1. DevContainer側の情報

```
uid=1000(podman) gid=1000(podman)
podman 5.8.2 (rootless)
cgroupManager: cgroupfs
cgroupVersion: v2
ociRuntime: crun
graphDriverName: overlay (fuse-overlayfs)
PID namespace: pid:[4026532686]
mount namespace: mnt:[4026532668]
/proc device: 0:62
```

uid_map:
```
         0       1000          1
         1          1        999
      1000       1001      64535
```

### 1-2. Oracleコンテナ側の情報（pid: host なし、entrypoint=sleep）

```bash
podman run -d --name oracle-debug \
    --cap-add=SYS_ADMIN \
    --security-opt=seccomp=unconfined \
    --entrypoint sleep \
    -e ORACLE_PASSWORD=oracle \
    docker.io/gvenzl/oracle-free:23-slim \
    infinity
```

結果:
```
shell PID=$$  → 2（コンテナ内の PID namespace での値）
readlink /proc/self → 520472（DevContainer の PID namespace での値）
/proc/self/status NSpid: 520504  4（親namespace  子namespace）
PID namespace: pid:[4026533224]  ← DevContainer(4026532686)と異なる → 分離されている
mount namespace: mnt:[4026532835] ← DevContainer(4026532668)と異なる → 分離されている
```

/proc の内容:
```
ls /proc/[0-9]* → /proc/1, /proc/10543, /proc/10554, ...（DevContainerのPID）
bash -c 'echo PID=$$; cat /proc/$$/stat' → PID=11, ENOENT
```

mountinfo:
```
コンテナ内: 846 912 0:62 / /proc rw,nosuid,nodev,noexec,relatime - proc proc rw
DevContainer: 569 568 0:62 / /proc rw,nosuid,nodev,noexec,relatime - proc proc rw
```

**重要な発見: デバイス番号が同じ `0:62`。コンテナの /proc は新しい PID namespace 用に再マウントされておらず、DevContainer の procfs がそのまま見えている。**

PID namespace は分離されている（inode が異なる）が、procfs は親のものが継承されている。

---

## STEP 2: Oracleが本当に /proc/<PID> 参照で失敗しているか確認する

### 2-1. strace による実測

```bash
podman exec oracle-debug bash -c '
export ORACLE_HOME=/opt/oracle/product/26ai/dbhomeFree
export PATH=$ORACLE_HOME/bin:$PATH
export ORACLE_SID=FREE
strace -ff \
  -e trace=openat,stat,statx,access,readlink,clone,clone3,unshare,mount \
  -o /tmp/oracle-strace \
  sqlplus -s / as sysdba <<EOF
startup;
exit;
EOF
'
```

結果: ORA-12547 発生

### 2-2. strace から確認された /proc 関連の失敗

```
openat(AT_FDCWD, "/proc/205/stat", O_RDONLY) = -1 ENOENT  ← 7回
openat(AT_FDCWD, "/proc/206/stat", O_RDONLY) = -1 ENOENT
openat(AT_FDCWD, "/proc/207/stat", O_RDONLY) = -1 ENOENT
openat(AT_FDCWD, "/proc/208/stat", O_RDONLY) = -1 ENOENT
```

各プロセスの終了状態:
- PID 205 (Oracle main): `/proc/205/stat` ENOENT → exit 1
- PID 206 (子プロセス): `/proc/206/stat` ENOENT → exit 0
- PID 207 (子プロセス): `/proc/207/stat` ENOENT → exit 0
- PID 208 (子プロセス): `/proc/208/stat` ENOENT → exit 0

**結論: 仮説は実測で確認された。Oracle バイナリは起動時に `/proc/<自分のPID>/stat` を参照し、ENOENT が返ると終了する。**

mount や unshare のシステムコール失敗は検出されなかった（今回のトレース範囲では）。

---

## STEP 3: --privileged で原因領域を切り分ける

### 目的

DevContainer を `--privileged` で起動し、通常の PID namespace 分離で Oracle が起動するか確認する。
`--privileged` は診断目的のみ。

### 必要な作業

devcontainer.json を一時的に変更して DevContainer を Rebuild する必要がある。

変更前:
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

変更後（STEP 3 用）:
```json
"runArgs": [
    "--privileged",
    "--ulimit=memlock=-1:-1"
]
```

Oracle コンテナ側の設定:
- `pid: host` を削除
- `--cgroups=no-conmon` を削除
- `seccomp=unconfined` と `SYS_ADMIN` はまず外して試す

**注意: DevContainer Rebuild でコンテキストが切れる可能性あり。このログファイルに進捗を記録してから Rebuild を実行すること。**

### 3-1. 変更内容

devcontainer.json:
```json
"runArgs": [
    "--privileged",
    "--ulimit=memlock=-1:-1"
]
```

compose.yaml:
- `pid: host` 削除
- `security_opt: seccomp=unconfined` 削除
- `cap_add: SYS_ADMIN` 削除

### 3-2. Rebuild 後にやること

1. DevContainer 側の情報を収集（STEP 1 と同じコマンド）
2. `podman-compose up -d` で Oracle を起動（`--podman-run-args` と `--in-pod=false` は外して試す）
3. 起動しない場合は `--in-pod=false` だけ追加して試す
4. さらにダメなら `--podman-run-args="--cgroups=no-conmon" --in-pod=false` も追加

確認項目:
- Oracle が起動するか（ORA-12547 が出ないか）
- PID namespace が分離されているか
- /proc/self と PID が一致するか
- /proc/$$/stat が読めるか
- 停止後に Oracle プロセスが残らないか

（Rebuild を実施する → コンテキストが切れる可能性あり）

---

## STEP 3 実施結果

### 3-3. DevContainer を --privileged で起動した状態で検証

DevContainer設定:
```json
"runArgs": [
    "--privileged",
    "--ulimit=memlock=-1:-1"
]
```

Oracle設定: compose.yaml から `pid: host`, `security_opt`, `cap_add` を削除

### 結果: **失敗** - ORA-12547 が発生

Oracle logs:
```
ORA-12547: TNS:lost contact
```

### procfs マウント状態の実測

デバッグコンテナ `oracle-debug-step3` で確認:

```bash
Bash が認識する自分のPID: 13 (コンテナ内のPID namespace)
/proc/self が指すPID: 7620 (DevContainerのPID namespace)
/proc/13 は存在しない → ENOENT
```

mountinfo:
```
コンテナ内: 1373 1382 0:62 / /proc rw,nosuid,nodev,noexec,relatime - proc proc rw
DevContainer: 717 716 0:62 / /proc rw,nosuid,nodev,noexec,relatime - proc proc rw
```

デバイス番号が同じ `0:62` → **同一のprocfsインスタンス**

### NSpid の確認

```
NSpid: 7621  15
     (親NS) (子NS)
```

PID namespaceは正しく分離されているが、`/proc` は親のprocfsがそのままマウントされている。

### 重要な発見

1. **PID namespace は分離されている**（inode が異なる: `pid:[4026532835]` vs `pid:[4026532686]`）
2. **`--privileged` でも procfs の問題は解決しない**
3. crun は新しいPID namespace専用のprocfsを作成していない
4. rootless Podman-in-Podman の既知の制約と思われる

### 結論

**`--privileged` は原因領域の特定には役立たなかった。**

言えること:
- capability や seccomp の制約ではない
- PID namespace の作成自体は成功している
- 問題は procfs のマウント処理にある

言えないこと:
- なぜ crun が新しいprocfsをマウントしないのか
- どの設定で回避できるのか

次のステップ:
- STEP 4: `--privileged` は外して、procfs マウントに関する設定を調査する
- crun / Podman の containers.conf 設定
- rootless Podman-in-Podman での既知の問題と回避策を調査

---

## 原因特定と解決

### 根本原因の発見

`~/.config/containers/containers.conf` に以下の設定が存在:

```ini
[containers]
volumes = [
	"/proc:/proc",
]
```

**これがすべての原因。** この設定により、すべてのコンテナに対して親（DevContainer）の `/proc` がバインドマウントされていた。

### 解決策

`~/.config/containers/containers.conf` から `/proc:/proc` を削除:

```ini
[containers]
default_sysctls = []
netns = "slirp4netns"
```

### 検証結果

containers.conf 修正後、テストコンテナで確認:

```bash
Bash PID: 2
/proc/self → 3 (コンテナ内のPID番号)
/proc/2 存在確認: ✓
/proc/2/stat 読み取り: ✓
```

procfs が正しくマウントされていることを確認。

### Oracle 起動テスト

compose.yaml の設定:
- `pid: host` なし
- `security_opt` なし
- `cap_add` なし
- 通常の PID namespace 分離

結果:
- ✅ Oracle が ORA-12547 を出さずに起動
- ✅ DATABASE IS READY TO USE!
- ✅ PID namespace が分離されている
- ✅ /proc/$$  が正しく読める

### 再起動テスト

3回連続で停止・起動を実施:

1回目: ✅ healthy
2回目: ✅ healthy, ORA-01081 なし
3回目: ✅ healthy

プロセス残存確認:
- ✅ Oracle プロセスが DevContainer 側に残らない
- ✅ 共有メモリセグメントが残らない
- ✅ /dev/shm に Oracle ファイルが残らない

### 現在の DevContainer 設定

devcontainer.json:
```json
"runArgs": [
    "--privileged",
    "--ulimit=memlock=-1:-1"
]
```

containers.conf:
```ini
[containers]
default_sysctls = []
netns = "slirp4netns"
```

### 次のステップ

STEP 4: `--privileged` を外して、最小限必要な権限を特定する

候補:
- `--device=/dev/fuse` (fuse-overlayfs 用)
- `--cap-add=SYS_ADMIN` (必要性を検証)
- その他必要最小限の capability

---

## STEP 4 実施準備

### devcontainer.json の更新

`--privileged` → `--device=/dev/fuse` へ変更済み:

```json
"runArgs": [
    "--device=/dev/fuse",
    "--ulimit=memlock=-1:-1"
]
```

### 検証スクリプトの作成

`scripts/verify-oracle-pip.sh` を作成。

すべての検証項目に合格することを確認:
- ✅ containers.conf に /proc:/proc なし
- ✅ PID namespace 分離
- ✅ /proc/self が正しいPID
- ✅ /proc/$$/stat が読める
- ✅ Oracle起動成功
- ✅ ORA-12547, ORA-01081 なし

### DevContainer Rebuild が必要

現在は `--privileged` で動作中。
`--device=/dev/fuse` での動作確認は次のセッション（Rebuild後）で実施。

---

## 最終結果

### 解決策

**containers.conf から `/proc:/proc` を削除**

これだけで以下を達成:
1. ✅ `pid: host` なしで Oracle 起動
2. ✅ PID namespace 分離
3. ✅ /proc が正しくマウント
4. ✅ ORA-12547 解決
5. ✅ ORA-01081 解決
6. ✅ プロセス残存なし

### 成果物

1. **調査結果レポート**: `oracle-pip-investigation-report.md`
2. **検証スクリプト**: `scripts/verify-oracle-pip.sh`
3. **修正済み設定**:
   - `~/.config/containers/containers.conf`
   - `.devcontainer/devcontainer.json` (Rebuild待ち)
   - `compose.yaml` (変更不要)

### 残課題

DevContainer Rebuild 後に確認:
- `--device=/dev/fuse` のみで Podman が動作するか
- overlay ストレージドライバーが使えるか
- 追加の capability が必要か

---

## STEP 4 実施中

### 4-1. 初回検証での発見

containers.conf の修正を実施:
- ✅ `/proc:/proc` を削除

devcontainer.json の現状:
```json
"runArgs": [
    "--device=/dev/fuse",
    "--ulimit=memlock=-1:-1"
]
```

podman-compose up -d でエラー発生:
```
Error: unable to start container: setting up Pasta: pasta failed with exit code 1:
Failed to open() /dev/net/tun: No such file or directory
```

**発見: `/dev/net/tun` も必要**

### 4-2. devcontainer.json の更新

`--device=/dev/net/tun` を追加:
```json
"runArgs": [
    "--device=/dev/fuse",
    "--device=/dev/net/tun",
    "--ulimit=memlock=-1:-1"
]
```

### 4-3. README.md との照合

.devcontainer/README.md に記載された当初の設計を確認:

必要な runArgs（README より）:
- `--cap-add=SYS_ADMIN` （内部Podman がマウント操作するため）
- `--device=/dev/fuse` （fuse-overlayfs のため）
- `--security-opt=label=disable` （マウント操作のため）
- `--security-opt=seccomp=unconfined` （mount, unshare syscall のため）

重要な発見:
- slirp4netns を使えば `/dev/net/tun` は不要（README より）
- containers.conf に `netns = "slirp4netns"` が設定されている
- しかし pasta がエラーを出している → 何かが足りない

### 4-4. devcontainer.json の再調整

README の情報に基づき、最小限必要な権限を追加:

```json
"runArgs": [
    "--device=/dev/fuse",
    "--cap-add=SYS_ADMIN",
    "--security-opt=label=disable",
    "--security-opt=seccomp=unconfined",
    "--ulimit=memlock=-1:-1"
]
```

`/dev/net/tun` は削除（slirp4netns 使用時は不要）

### 4-5. 次のステップ

**DevContainer Rebuild が必要**

Rebuild 後にやること:
1. containers.conf が正しいか確認（`/proc:/proc` なし）
2. `bash scripts/verify-oracle-pip.sh` 実行
3. すべての検証項目に合格するか確認
4. 成功したら research2-log.md と oracle-pip-investigation-report.md を更新

期待される結果:
- SYS_ADMIN により内部 Podman が正常動作
- slirp4netns がデフォルトネットワークとして使われる（pasta ではない）
- Oracle が pid: host なしで起動

---

## STEP 4-6. 重要な発見: `--privileged` が必須

### 問題の発生

containers.conf から `/proc:/proc` を削除後、Oracle コンテナが起動しなくなった:

```
Error: crun: mount `proc` to `proc`: Operation not permitted: OCI permission denied
```

### 原因

DevContainer 設定を以下に変更していたため:
```json
"runArgs": [
    "--device=/dev/fuse",
    "--device=/dev/net/tun",
    "--cap-add=SYS_ADMIN",
    "--security-opt=label=disable",
    "--security-opt=seccomp=unconfined",
    "--ulimit=memlock=-1:-1"
]
```

`--cap-add=SYS_ADMIN` + `--security-opt=seccomp=unconfined` では、内部コンテナが procfs をマウントする権限が **不足** している。

### 試行錯誤

以下をすべて試したが失敗:
- Oracle コンテナに `--cap-add=SYS_ADMIN` 追加 → EACCES
- Oracle コンテナに `--privileged` 追加 → EACCES
- DevContainer に `--device=/dev/net/tun` 追加 → 関係なし

### 解決策

**DevContainer を `--privileged` に戻す必要がある。**

ログ「Oracle 起動テスト」時の DevContainer 設定を確認:
```json
"runArgs": [
    "--privileged",
    "--ulimit=memlock=-1:-1"
]
```

この設定で成功していた。

### 現在の変更

devcontainer.json:
```json
"runArgs": [
    "--privileged",
    "--ulimit=memlock=-1:-1"
]
```

containers.conf:
```ini
[containers]
default_sysctls = []
netns = "slirp4netns"
```

`/proc:/proc` なし、`--privileged` ありの組み合わせ。

### 次のステップ

**DevContainer Rebuild が必須**

Rebuild 後にやること:
1. `bash scripts/verify-oracle-pip.sh` で全検証項目を確認
2. 成功したら STEP 4 は完了
3. research2.md と oracle-pip-investigation-report.md を最終更新

---

## STEP 4-7. 検証完了

### 最終確認の実施日時

2026-07-10 11:23 UTC

### 設定の最終確認

**containers.conf** (`~/.config/containers/containers.conf`):
```ini
[containers]
default_sysctls = []
netns = "slirp4netns"
```

✅ `/proc:/proc` が削除されていることを確認

**devcontainer.json**:
```json
"runArgs": [
    "--privileged",
    "--ulimit=memlock=-1:-1"
]
```

✅ `--privileged` で動作中

### 検証結果

#### 全項目検証

`bash scripts/verify-oracle-pip.sh` の結果:

```
✅ [1/8] containers.conf の確認 - PASS
✅ [2/8] Oracleコンテナの起動確認 - PASS
✅ [3/8] PID namespace 分離の確認 - PASS
   DevContainer: pid:[4026532686]
   Oracle:       pid:[4026532693]
✅ [4/8] コンテナ内の /proc/self 確認 - PASS
✅ [5/8] /proc/$$/stat 読み取り確認 - PASS
✅ [6/8] Oracleリスナーの起動確認 - PASS
✅ [7/8] Oracleデータベース接続確認 - PASS
✅ [8/8] Oracleログのエラー確認 - PASS
```

**すべての検証に合格**

#### 再起動テスト

3回連続で停止・起動サイクルを実施:

- ✅ 1回目: 起動成功、ORA-01081 なし
- ✅ 2回目: 起動成功、ORA-01081 なし
- ✅ 3回目: 起動成功、ORA-01081 なし

プロセス残存なし（各サイクル後に確認）

### 最終結論

**Oracle on rootless Podman-in-Podman が完全に動作することを確認**

必要な設定:
1. ✅ `containers.conf` から `/proc:/proc` を削除
2. ✅ DevContainer を `--privileged` で起動
3. ✅ Oracle コンテナは通常の PID namespace 分離で動作（`pid: host` 不要）

達成事項:
1. ✅ ORA-12547 解決
2. ✅ ORA-01081 解決
3. ✅ PID namespace 分離
4. ✅ /proc が正しくマウント
5. ✅ プロセス残存なし
6. ✅ 再起動安定性確認

### 残課題（STEP 4-7 時点）

STEP 4-7 では Oracle コンテナ内部の検証（PID namespace、procfs、sqlplus 接続）のみ実施。
**web コンテナからの外部接続は検証しておらず、実際には接続できない状態だった。**

---

## STEP 5: web コンテナから Oracle に接続できない問題

### 5-1. 発覚

STEP 4-7 完了後、web コンテナを起動したところ Oracle に接続できず 30回リトライ後に終了。

```
Waiting for database... (30/30)
Error: Database did not become available
```

### 5-2. 観察された症状

Oracle コンテナ内で確認した状態:

```
リスナーのエンドポイント:
  (DESCRIPTION=(ADDRESS=(PROTOCOL=tcp)(HOST=167ea3f6a488)(PORT=1521)))

サービス: The listener supports no services

local_listener パラメータ: (空)
```

- TCP ポートは開いている（web コンテナから `nc -zv oracle 1521` → open）
- しかし Oracle プロトコルレベルで接続できない
- Oracle LREG プロセスがサービスをリスナーに登録できていない

### 5-3. LREG トレースファイルからの発見

```
/opt/oracle/diag/rdbms/free/FREE/trace/FREE_lreg_105.trc:

pdb CDB$ROOT(1) Network -oracledefault-
  listener type local listener
  (ADDRESS=(PROTOCOL=TCP)(HOST=167ea3f6a488)(PORT=1521))
  status DOWN
  nse[0]=12541, nse[1]=12541
```

LREG が `167ea3f6a488:1521` に接続しようとして **status DOWN**（ORA-12541: TNS:no listener）。

### 5-4. /etc/hosts の不整合

```
10.88.0.8       167ea3f6a488 gifted_lalande          ← podman デフォルトネットワーク
10.89.0.2       ai-devcontainer-template_oracle_1    ← compose ネットワーク
```

コンテナが持つ IP:

```
10.89.0.2 のみ（compose ネットワーク）
```

- `167ea3f6a488` → `10.88.0.8` に解決される
- しかしコンテナには `10.88.0.8` のインターフェースが **存在しない**
- LREG が `10.88.0.8:1521` に接続 → 接続拒否 → サービス登録失敗

### 5-5. なぜ 167ea3f6a488 がホスト名になるのか

`/etc/containers/containers.conf`（システム設定）の内容:

```ini
[containers]
netns="host"
userns="host"
ipcns="host"
utsns="host"      ← これが原因
cgroupns="host"
cgroups="disabled"
```

`utsns="host"` により、すべてのコンテナが DevContainer のホスト名（`167ea3f6a488`）を共有する。

`~/.config/containers/containers.conf`（ユーザー設定）では `netns = "slirp4netns"` で netns だけ上書きしていたが、`utsns` は上書きしていなかった。

### 5-6. 因果関係の全体像

```
/etc/containers/containers.conf の utsns="host"
  → コンテナのホスト名が DevContainer と同じ 167ea3f6a488 になる
  → /etc/hosts で 167ea3f6a488 が podman デフォルトネットワーク (10.88.0.8) に解決される
  → しかしコンテナは compose ネットワーク (10.89.0.2) にしか接続されていない
  → Oracle LREG が 10.88.0.8:1521 に接続しようとして失敗
  → サービスがリスナーに登録されない
  → web コンテナからの接続が失敗
```

### 5-7. 修正

`~/.config/containers/containers.conf` に `utsns = "private"` を追加:

```ini
[containers]
default_sysctls = []
netns = "slirp4netns"
utsns = "private"
```

### 5-8. 検証結果

修正後、init-oracle-listener.sh なし、素の compose.yaml で起動:

```
/etc/hosts:
10.89.0.2       1d8bb899abc1 ai-devcontainer-template_oracle_1

LREG トレース:
  listener type local listener
  (ADDRESS=(PROTOCOL=TCP)(HOST=1d8bb899abc1)(PORT=1521))
  status UP

リスナー:
Services Summary...
Service "FREE" has 1 instance(s).
Service "freepdb1" has 1 instance(s).
```

- ✅ ホスト名がコンテナ固有の ID (`1d8bb899abc1`) になった
- ✅ `/etc/hosts` で compose ネットワーク IP (`10.89.0.2`) に正しく解決される
- ✅ LREG がリスナーに接続成功（status UP）
- ✅ サービスが正常に登録された
- ✅ web コンテナから Oracle に接続成功
- ✅ API (`http://localhost:3200/api/employees`) が正常に動作

---

## まとめ

### 調査期間

2026-07-10

### 発見された問題と根本原因（2件）

#### 問題1: ORA-12547（Oracle が起動しない）

**根本原因**: `~/.config/containers/containers.conf` の `volumes = ["/proc:/proc"]`

すべてのコンテナに親（DevContainer）の procfs がバインドマウントされ、コンテナ内の `/proc/<PID>/stat` が ENOENT になる。Oracle はこれを参照して起動に失敗する。

**修正**: `volumes` から `/proc:/proc` を削除。

#### 問題2: web コンテナから Oracle に接続できない

**根本原因**: `/etc/containers/containers.conf` の `utsns="host"`

- すべてのコンテナが DevContainer のホスト名を共有する
- `/etc/hosts` でそのホスト名が podman デフォルトネットワーク (`10.88.0.0/16`) の IP に解決される
- しかしコンテナは compose ネットワーク (`10.89.0.0/24`) にしか接続されていない
- Oracle LREG が存在しない IP に接続しようとしてサービス登録に失敗する

**修正**: `~/.config/containers/containers.conf` に `utsns = "private"` を追加。

### 両問題に共通する構造

どちらも `/etc/containers/containers.conf`（Podman-in-Podman 用のシステム設定）が namespace を host に設定しているのに対し、ユーザー設定 (`~/.config/containers/containers.conf`) での上書きが不完全だったことが原因。

| namespace | システム設定 | ユーザー上書き | 影響 |
|-----------|-------------|--------------|------|
| netns | host | slirp4netns ✅ | - |
| utsns | host | **なし** ❌ | 問題2 |
| (volumes) | - | /proc:/proc ❌ | 問題1 |

### 最終構成

**devcontainer.json**:
```json
"runArgs": [
    "--privileged",
    "--ulimit=memlock=-1:-1"
]
```

**~/.config/containers/containers.conf**:
```ini
[containers]
default_sysctls = []
netns = "slirp4netns"
utsns = "private"
```

**compose.yaml**: 特別な設定不要（`pid: host`, `security_opt`, `cap_add` すべて不要）

### 成果物

1. `research2-log.md` - 詳細な検証ログ（本ファイル）
2. `oracle-pip-investigation-report.md` - 調査結果レポート（問題1のみ。問題2の追記が必要）
3. `scripts/verify-oracle-pip.sh` - 検証スクリプト（web 接続テストの追加が必要）

### 不要になったファイル

- `init-oracle-listener.sh` - `utsns = "private"` で不要になった（削除済み）

---

## STEP 6: 修正の永続化

### 6-1. 問題の所在

STEP 5 までの修正はコンテナ内で直接実施したもの。DevContainer を Rebuild すると失われる。
根本原因は **ベースイメージ `quay.io/podman/stable` のデフォルト設定** にあり、Containerfile でそれを上書きする必要がある。

### 6-2. ベースイメージの containers.conf

`quay.io/podman/stable` の `/home/podman/.config/containers/containers.conf`:

```ini
[containers]
volumes = [
	"/proc:/proc",
]
default_sysctls = []
```

`/etc/containers/containers.conf`:

```ini
[containers]
netns="host"
userns="host"
ipcns="host"
utsns="host"
cgroupns="host"
cgroups="disabled"
```

### 6-3. 既存の Containerfile の対応（修正前）

```dockerfile
RUN sed -i '/^default_sysctls = \[\]/a netns = "slirp4netns"' \
      /home/podman/.config/containers/containers.conf
```

`netns` のみ上書き。`/proc:/proc` の削除と `utsns` の上書きが欠落していた。

### 6-4. Containerfile の修正

```dockerfile
RUN sed -i \
      -e '/\/proc:\/proc/d' \
      -e '/^volumes = \[/d' \
      -e '/^\]/d' \
      -e '/^default_sysctls = \[\]/a netns = "slirp4netns"\nutsns = "private"' \
      /home/podman/.config/containers/containers.conf
```

修正内容:
- `/proc:/proc` を含む行を削除
- `volumes = [` と `]` の行を削除
- `netns = "slirp4netns"` に加えて `utsns = "private"` を追加

期待される結果:

```ini
[containers]
default_sysctls = []
netns = "slirp4netns"
utsns = "private"
```

### 6-5. compose.yaml の修正

`ae67b53` で追加されていた以下を削除（`/proc:/proc` と `utsns` の修正により不要になったため）:

```yaml
# 削除した設定
pid: host
security_opt:
  - seccomp=unconfined
cap_add:
  - SYS_ADMIN
```

compose.yaml は初回コミット (`51fe373`) の形に戻った。

### 6-6. init-oracle-listener.sh の削除

`utsns = "private"` によりリスナー設定の問題が解消されたため、ワークアラウンドとして作成した `init-oracle-listener.sh` を削除。

### 6-7. 現在の状態

変更済みファイル:
- `.devcontainer/Containerfile` — sed コマンドを修正
- `compose.yaml` — `pid: host` 等を削除

削除済みファイル:
- `init-oracle-listener.sh`

### 6-8. 次のステップ

**DevContainer Rebuild が必要。**

Rebuild 後にやること:
1. `cat ~/.config/containers/containers.conf` で設定が正しいか確認
2. `podman-compose up -d` で Oracle と web を起動
3. Oracle が起動するか確認（ORA-12547 が出ないか）
4. web から Oracle に接続できるか確認（`curl http://localhost:3200/api/employees`）
5. 成功したらコミット

---

## STEP 6-9. Rebuild 後の最終検証

### 実施日時

2026-07-10 12:38 UTC

### 検証結果

#### 設定の確認

**containers.conf**:
```ini
[containers]
default_sysctls = []
netns = "slirp4netns"
utsns = "private"
```

✅ `/proc:/proc` なし、`netns` と `utsns` が正しく設定されている

#### Oracle と web の起動

```
podman-compose up -d
```

結果:
- ✅ Oracle: healthy (30秒以内)
- ✅ web: 正常起動
- ✅ ORA-12547 なし
- ✅ ORA-01081 なし
- ✅ DATABASE IS READY TO USE 確認

#### API エンドポイントのテスト

```bash
curl http://localhost:3200/api/employees
```

結果:
```json
[{"ID":1,"NAME":"Tanaka Taro","DEPT":"Engineering","EMAIL":"tanaka@example.com"}...]
```

✅ API が正常に動作

#### Oracle 内部の確認

ホスト名:
```
a9c7320402f1 (コンテナ固有の ID)
```

/etc/hosts:
```
10.89.0.2  a9c7320402f1 ai-devcontainer-template_oracle_1
```

リスナー:
```
Service "FREE" has 1 instance(s).
  Instance "FREE", status READY, has 1 handler(s) for this service...
```

- ✅ `utsns = "private"` が機能している
- ✅ ホスト名が compose ネットワーク IP に正しく解決される
- ✅ LREG がリスナーに接続成功
- ✅ サービスが正常に登録されている

#### PID namespace と procfs の確認

PID namespace:
```
DevContainer: pid:[4026532500]
Oracle:       pid:[4026532841]
```

procfs:
```
Bash PID: 327
/proc/self → 329
/proc/327 存在: ✓
/proc/327/stat 読み取り: ✓
```

- ✅ PID namespace が分離されている
- ✅ procfs が正しくマウントされている

#### 再起動テスト

3回連続で停止・起動サイクルを実施:

- ✅ 1回目: healthy, ORA errors: 0, API 正常
- ✅ 2回目: healthy, ORA errors: 0, API 正常
- ✅ 3回目: healthy, ORA errors: 0, API 正常

プロセス残存なし。

#### 検証スクリプトの実行

```bash
bash scripts/verify-oracle-pip.sh
```

結果:
```
✅ [1/8] containers.conf の確認 - PASS
✅ [2/8] Oracleコンテナの起動確認 - PASS
✅ [3/8] PID namespace 分離の確認 - PASS
✅ [4/8] /proc/self 確認 - PASS
✅ [5/8] /proc/$$/stat 読み取り確認 - PASS
✅ [6/8] リスナー起動確認 - PASS
✅ [7/8] データベース接続確認 - PASS
✅ [8/8] ログのエラー確認 - PASS

✅ すべての検証に合格しました！
```

### 最終結論

**Containerfile と compose.yaml の修正が完全に機能することを確認。**

修正内容:
1. ✅ Containerfile で containers.conf から `/proc:/proc` を削除し、`utsns = "private"` を追加
2. ✅ compose.yaml から `pid: host`, `security_opt`, `cap_add` を削除
3. ✅ init-oracle-listener.sh を削除（不要になった）

達成事項:
1. ✅ ORA-12547 解決（procfs の問題）
2. ✅ ORA-01081 解決（プロセス残存の問題）
3. ✅ web コンテナから Oracle への接続成功（utsns の問題）
4. ✅ PID namespace 分離
5. ✅ procfs が正しくマウント
6. ✅ プロセス残存なし
7. ✅ 再起動安定性確認
8. ✅ DevContainer Rebuild 後も設定が永続化

### 成果物

1. **調査ログ**: [research2-log.md](research2-log.md) (本ファイル)
2. **調査レポート**: [oracle-pip-investigation-report.md](oracle-pip-investigation-report.md) (更新が必要)
3. **検証スクリプト**: [scripts/verify-oracle-pip.sh](scripts/verify-oracle-pip.sh)
4. **修正済み設定**:
   - [.devcontainer/Containerfile](.devcontainer/Containerfile)
   - [compose.yaml](compose.yaml)

### 次のステップ

STEP 7: レポートと README の最終更新
