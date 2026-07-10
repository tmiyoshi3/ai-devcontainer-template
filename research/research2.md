Podman-in-Podman環境でOracleコンテナを通常のPID namespace分離のまま起動できるか検証してください。

## 背景

現在の構成は以下です。

```text
Mac
└─ Podman Machine（Linux VM）
   └─ 外側Podman
      └─ DevContainer
         └─ rootless Podman-in-Podman
            └─ Oracleコンテナ
               └─ Oracleプロセス
```

このDevContainerの目的は、ローカルPCのファイルシステムや外側Podmanからできるだけ隔離された、自己完結型の開発環境を提供することです。

DevContainer内には以下を用意しています。

* rootless Podman-in-Podman
* Claude Code（GCP Vertex AI経由）
* Playwright MCP
* アプリケーション開発・テスト環境
* Oracleコンテナ

以下はセキュリティ要件として維持してください。

* 外側PodmanのソケットをDevContainerへマウントしない
* Mac側のファイルシステムを新たにマウントしない
* OracleをDevContainerの外側で起動する方式には変更しない
* `--privileged`は常用構成にしない
* 必要性を確認できていないcapabilityやsecurity optionを恒久追加しない

## 現在の問題

通常のPID namespace分離でOracleコンテナを起動すると、Oracleが起動直後に終了し、以下のエラーが発生します。

```text
ORA-12547: TNS:lost contact
```

現在は回避策として以下を使用しています。

`compose.yaml`:

```yaml
pid: host
```

起動コマンド:

```bash
podman-compose \
  --podman-run-args="--cgroups=no-conmon" \
  --in-pod=false \
  up -d
```

この構成ではOracleは起動しますが、`pid: host`の副作用として、コンテナ停止後にもOracleの子プロセスや共有メモリがDevContainer側に残ります。

その結果、次回起動時に以下のような問題が発生します。

```text
ORA-01081: cannot start already-running ORACLE
```

## 現在の原因仮説

現在の仮説は以下です。

1. 内側のrootless Podmanは、Oracleコンテナ専用のPID namespaceを作成している
2. しかし、そのPID namespaceに対応したprocfsをOracleコンテナの`/proc`へ正しくマウントできていない
3. Oracleコンテナ内の`/proc`が、DevContainer側のPID namespaceを基準にした内容になっている
4. Oracleが認識する自身のPIDと、`/proc/<PID>`に存在するPIDが一致しない
5. Oracleが`/proc/<自身のPID>/stat`などを参照した際に`ENOENT`となり、起動に失敗している

例:

```text
Oracleコンテナから見たPID: 8
DevContainerから見たPID:    12345

Oracleが参照:
  /proc/8/stat

実際のprocfs上:
  /proc/12345/stat
```

ただし、この原因はまだ仮説です。実測せずに断定しないでください。

## 目的

`pid: host`を使用せず、Oracleコンテナ固有のPID namespaceと、それに対応した正常な`/proc`を使用してOracleを起動できる構成を見つけることです。

目指す構成は以下です。

```text
DevContainer
└─ rootless Podman
   └─ Oracleコンテナ
      ├─ Oracleコンテナ固有のPID namespace
      ├─ Oracleコンテナ固有のmount namespace
      └─ PID namespaceと整合したprocfs
```

## ゴール

以下をすべて満たすことをゴールとします。

1. `compose.yaml`から`pid: host`を削除できる
2. OracleコンテナとDevContainerのPID namespaceが分離されている
3. Oracleコンテナ内で、プロセスが認識するPIDと`/proc`上のPIDが一致する
4. Oracleが`ORA-12547`を出さずに起動する
5. Oracleコンテナ停止後に、OracleのプロセスがDevContainer側へ残存しない
6. 再起動時に`ORA-01081`が発生しない
7. 外側Podmanソケットをマウントしない
8. Mac側のファイルシステムを新たに公開しない
9. 常用構成では`--privileged`を使用しない
10. 必要な権限を実測に基づいて最小化する

## 検証方針

結論を先に決めず、以下の順番で段階的に検証してください。

設定を複数同時に変更せず、原則として1回の検証で1つの要因だけを変えてください。

各検証では必ず以下を記録してください。

* 変更した設定
* 実行したコマンド
* 実際の出力
* 成功／失敗
* その結果から言えること
* 次の検証へ進む根拠

## STEP 1: 現在の状態を実測する

まず、`pid: host`を使用しない通常のPID namespace分離状態で問題を再現してください。

Oracleコンテナがすぐ終了して`podman exec`できない場合は、以下を検討してください。

* Oracleのentrypointを一時的にshellまたはsleepへ差し替える
* 同じイメージをデバッグ用コマンドで起動する
* OCI runtimeまたはconmonのログを詳細化する
* 必要であればOracle起動コマンドのみ手動で実行する

以下を確認してください。

### DevContainer側

```bash
id
podman info --debug
podman version
podman unshare cat /proc/self/uid_map
podman unshare cat /proc/self/gid_map
findmnt /proc
cat /proc/self/mountinfo
readlink /proc/self/ns/pid
readlink /proc/self/ns/mnt
cat /proc/self/status | grep -E '^(Pid|NSpid|Uid|Gid|Cap)'
```

### Oracleコンテナ側

```bash
echo "shell PID=$$"
readlink /proc/self
cat /proc/self/status | grep -E '^(Pid|NSpid|Uid|Gid|Cap)'
readlink /proc/self/ns/pid
readlink /proc/self/ns/mnt
findmnt /proc
cat /proc/self/mountinfo
ls -ld /proc/$$
cat /proc/$$/stat
```

OracleコンテナのPIDをDevContainer側でも確認してください。

```bash
podman inspect <oracle-container>
podman top <oracle-container> pid hpid user command
ps -ef | grep -E 'oracle|pmon|smon|tnslsnr'
```

以下を確認してください。

* Oracleコンテナから見たPID
* DevContainerから見た同一プロセスのPID
* `/proc/self`がどのPIDを指しているか
* `/proc/$$`が存在するか
* OracleコンテナとDevContainerのPID namespace inodeが異なるか
* OracleコンテナとDevContainerのmount namespace inodeが異なるか
* Oracleコンテナ内のprocfsがどのようにマウントされているか

## STEP 2: Oracleが本当に`/proc/<PID>`参照で失敗しているか確認する

可能であれば、Oracle起動処理を`strace`してください。

対象例:

```bash
strace -ff \
  -e trace=openat,open,read,stat,statx,access,readlink,clone,clone3,unshare,mount \
  -o /tmp/oracle-strace \
  <Oracleの起動コマンド>
```

以下のような失敗があるか確認してください。

```text
openat(..., "/proc/<PID>/stat", ...) = -1 ENOENT
```

または、

```text
mount(...) = -1 EPERM
mount(...) = -1 EACCES
unshare(...) = -1 EPERM
clone3(...) = -1 EPERM
```

Oracleバイナリを直接`strace`できない場合は、以下も確認してください。

* OCI runtimeのdebugログ
* `podman --log-level=debug`
* `journalctl`相当のログ
* `dmesg`でseccomp拒否やauditログが見えるか
* conmon／crun／runcのエラー

`ORA-12547`だけから原因を断定せず、OSレベルの失敗を特定してください。

## STEP 3: `--privileged`で原因領域を切り分ける

これは診断目的のみです。恒久設定にはしないでください。

DevContainerを一時的に以下で起動してください。

```json
{
  "runArgs": [
    "--privileged",
    "--ulimit=memlock=-1:-1"
  ]
}
```

この状態で以下を外してください。

* Oracleサービスの`pid: host`
* `--cgroups=no-conmon`
* Oracle側で原因と無関係と思われる暫定設定

その上で、通常のPID namespace分離でOracleを起動してください。

確認項目:

* Oracleが起動するか
* OracleコンテナとDevContainerのPID namespaceが分離されているか
* Oracleコンテナ内の`/proc/self`とPIDが一致するか
* `/proc/$$/stat`が読めるか
* 停止後にOracleプロセスが残らないか

成功した場合でも、次のように結論付けないでください。

```text
CAP_SYS_ADMIN不足が原因だった
```

`--privileged`は複数の制約をまとめて解除するため、この段階で言えるのは以下までです。

```text
DevContainerに設定されたcapability、seccomp、マウント、デバイス、
LSM、cgroupなどの制約のいずれかが原因に関係している
```

## STEP 4: `--privileged`を外し、必要な権限を個別に特定する

`--privileged`で成功した場合、必ず外したうえで、設定を1つずつ追加してください。

優先順位は、実際に確認されたエラーに基づいて決めてください。

### 候補A: `/dev/fuse`

内側Podmanのストレージドライバーに必要であれば、以下を確認してください。

```json
{
  "runArgs": [
    "--device=/dev/fuse"
  ]
}
```

合わせて以下を確認してください。

```bash
podman info --debug | grep -A20 -i store
which fuse-overlayfs
ls -l /dev/fuse
```

### 候補B: `CAP_SYS_ADMIN`

procfsまたはmount namespace関連の`EPERM`が確認された場合のみ試してください。

```json
{
  "runArgs": [
    "--cap-add=SYS_ADMIN",
    "--ulimit=memlock=-1:-1"
  ]
}
```

この設定だけでOracleが起動するか確認してください。

`seccomp=unconfined`はまだ追加しないでください。

### 候補C: seccomp

ログや`strace`によりseccomp拒否が確認できた場合のみ、以下を試してください。

```json
{
  "runArgs": [
    "--cap-add=SYS_ADMIN",
    "--security-opt=seccomp=unconfined",
    "--ulimit=memlock=-1:-1"
  ]
}
```

成功した場合、どのシステムコールがデフォルトseccompプロファイルで拒否されていたか可能な限り特定してください。

最終的には`seccomp=unconfined`を残すのではなく、必要なシステムコールだけを許可したカスタムseccompプロファイルへ置き換えられるか評価してください。

ただし、カスタムプロファイルは実測したシステムコールに基づいて作成してください。推測だけで許可リストを作らないでください。

### 候補D: その他のcapability

以下は必要性がログで確認された場合のみ追加してください。

* `MKNOD`
* `NET_ADMIN`
* `SETUID`
* `SETGID`
* `SYS_RESOURCE`
* `IPC_LOCK`

一度にまとめて追加しないでください。

Oracleコンテナ自身に必要なcapabilityと、DevContainer内のPodman／OCI runtimeに必要なcapabilityを区別してください。

```text
devcontainer.json
  → 内側Podman／OCI runtimeが子コンテナを作るための権限

compose.yaml
  → Oracleプロセス自身が使用する権限
```

同じcapabilityを両方へ無条件に追加しないでください。

## STEP 5: cgroupとPodモードを再評価する

通常のPID namespace分離が成立した場合、以下が本当に必要か再評価してください。

```bash
--cgroups=no-conmon
--in-pod=false
```

それぞれについて確認してください。

### `--cgroups=no-conmon`

* これを外すと何が失敗するか
* conmon用cgroup作成のどの処理で失敗するか
* rootless cgroup v2の設定に問題がないか
* cgroup managerが`systemd`か`cgroupfs`か
* `podman info --debug`上のcgroup設定

### `--in-pod=false`

* 現在使用している`podman-compose`のバージョン
* デフォルトでPodが作成されるか
* `podman pod ps`の結果
* `pid: host`を外した後もPodモードを無効化する必要があるか

`pid: host`との競合を避けるためだけに必要だった場合は、通常のPID namespace分離へ戻した後に削除できる可能性があります。

## STEP 6: Oracle停止時の動作を検証する

最終候補構成で以下を複数回繰り返してください。

```bash
podman-compose up -d
podman-compose down
podman-compose up -d
podman-compose down
```

各停止後に以下を確認してください。

```bash
ps -ef | grep -E 'oracle|pmon|smon|tnslsnr'
ipcs -m
ls -la /dev/shm | grep -E 'ora_|orahpatch'
podman ps -a
```

以下を満たすことを確認してください。

* Oracleプロセスが残らない
* Oracleの共有メモリが不正に残らない
* 手動の`kill -9`が不要
* `podman unshare rm /dev/shm/ora_*`が不要
* 再起動時に`ORA-01081`が出ない

ゾンビプロセスがある場合は、単に無害と判断せず、親PIDと回収されない理由も確認してください。

## STEP 7: 最終構成のセキュリティ評価

最終的に必要となった設定ごとに、以下を整理してください。

* 何のために必要か
* どのエラーまたは実測結果で必要性が判明したか
* DevContainerからPodman Machineへの隔離をどの程度弱めるか
* Macのファイルシステムへの到達可能性を増やすか
* 外側Podmanの操作権限を与えるか
* 代替手段があるか
* 削除した場合に何が壊れるか

特に以下は重点的に評価してください。

```text
CAP_SYS_ADMIN
seccomp=unconfined
/dev/fuse
IPC_LOCK
SYS_RESOURCE
```

外側Podmanソケットをマウントする提案は行わないでください。

## 期待する成果物

調査後、以下を作成してください。

### 1. 調査結果レポート

以下の形式でまとめてください。

```markdown
# Oracle on rootless Podman-in-Podman 調査結果

## 結論

## 実際の原因

## 原因を確認した証拠

## PID namespaceの状態

## procfsの状態

## strace／runtimeログの結果

## 検証した設定一覧

| No. | DevContainer設定 | Oracle設定 | 結果 | 分かったこと |
|---|---|---|---|---|

## 最小構成

## 必要な権限と根拠

## 不要だった設定

## 残存リスク

## 再現手順

## ロールバック手順
```

### 2. 最終的な設定差分

以下のファイルについて、必要な変更を提示してください。

* `.devcontainer/devcontainer.json`
* `compose.yaml`
* Podmanまたはcontainers.conf関連設定
* 起動スクリプト
* 停止スクリプト

変更は最小限にしてください。

### 3. 検証スクリプト

以下を自動確認するスクリプトを作成してください。

* OracleコンテナとDevContainerのPID namespaceが異なる
* Oracleコンテナ内の`/proc/self`が正しいPIDを指す
* `/proc/$$/stat`が読める
* Oracleリスナーが起動している
* `FREEPDB1`へ接続できる
* コンテナ停止後にOracleプロセスが残らない
* 共有メモリが不正に残らない
* 2回以上連続で起動・停止できる

例:

```text
scripts/verify-oracle-pip.sh
```

スクリプトは失敗時に、どの検証で失敗したか分かるようにしてください。

## 重要事項

* 現在の原因仮説を事実として扱わないでください
* `ORA-12547`だけで原因を決めないでください
* `--privileged`で成功しても、そのまま恒久設定にしないでください
* 複数のcapabilityをまとめて追加しないでください
* `SYS_ADMIN + seccomp=unconfined`を最初から正解と決めないでください
* 実測結果なしに「rootlessだから不可能」と結論付けないでください
* 既存のファイルを破壊的に変更する前にバックアップまたはGit差分を確認してください
* Oracleのボリュームを削除する場合は、削除理由を提示し、データ消失が発生することを明示してください
* Mac側ファイルのマウント、外側Podmanソケットの共有、Oracleの外側起動は今回の解決策の対象外です
* 最終回答では、確認できた事実と推測を明確に区別してください
