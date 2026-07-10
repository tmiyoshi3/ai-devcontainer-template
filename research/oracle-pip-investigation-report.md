# Oracle on rootless Podman-in-Podman 調査結果

調査日: 2026-07-10

## 結論

**containers.conf の誤った設定が2件ありました。両方を修正することで、`pid: host` なしで Oracle が正常に動作します。**

1. **問題1（ORA-12547）**: `volumes = ["/proc:/proc"]` - procfs のバインドマウントにより Oracle が起動しない
2. **問題2（外部接続不可）**: `utsns="host"` - リスナーへのサービス登録が失敗し、web コンテナから接続できない

## 実際の原因

### 問題1: `/proc:/proc` バインドマウント → ORA-12547

`~/.config/containers/containers.conf` に以下の設定が存在していました：

```ini
[containers]
volumes = [
	"/proc:/proc",
]
```

この設定により、すべてのコンテナに対して親（DevContainer）の `/proc` がバインドマウントされていました。その結果：

1. PID namespace は正しく分離される
2. しかし `/proc` は親の procfs がバインドマウントされる
3. コンテナ内のプロセスが認識する自分の PID（例: 2）
4. `/proc/self` が指す PID（例: 7620）が異なる
5. コンテナ内の `/proc/2` が存在しない → `ENOENT`
6. Oracle が `/proc/<PID>/stat` を読もうとして失敗 → `ORA-12547`

### 問題2: `utsns="host"` → 外部接続不可

`/etc/containers/containers.conf`（システム設定）に以下が存在：

```ini
[containers]
utsns="host"
```

ユーザー設定（`~/.config/containers/containers.conf`）で上書きされていなかったため、すべてのコンテナが DevContainer のホスト名を共有していました。その結果：

1. Oracle コンテナのホスト名が DevContainer と同じになる（例: `167ea3f6a488`）
2. `/etc/hosts` でそのホスト名が podman デフォルトネットワーク（`10.88.0.0/16`）の IP に解決される
3. しかしコンテナは compose ネットワーク（`10.89.0.0/24`）にしか接続されていない
4. Oracle LREG が存在しない IP（`10.88.0.8:1521`）に接続しようとする
5. リスナーへのサービス登録が失敗（status DOWN）
6. web コンテナから Oracle に接続できない

## 原因を確認した証拠

### 1. procfsマウント状態の実測

**修正前**（`/proc:/proc` バインドマウントあり）:

```bash
# コンテナ内
Bash PID: 2
readlink /proc/self → 520472 (DevContainerのPID)
ls /proc/2 → ENOENT

# mountinfo
デバイス番号: 0:62 (DevContainerと同じ)
```

**修正後**（`/proc:/proc` バインドマウントなし）:

```bash
# コンテナ内
Bash PID: 2
readlink /proc/self → 3 (コンテナ内のPID)
ls /proc/2 → 存在する ✓
cat /proc/2/stat → 読める ✓

# mountinfo
新しいprocfsインスタンス
```

### 2. strace による実測（問題1）

`/proc:/proc` バインドマウントありの状態で、Oracle の strace 結果：

```
openat(AT_FDCWD, "/proc/205/stat", O_RDONLY) = -1 ENOENT  
openat(AT_FDCWD, "/proc/206/stat", O_RDONLY) = -1 ENOENT
openat(AT_FDCWD, "/proc/207/stat", O_RDONLY) = -1 ENOENT
openat(AT_FDCWD, "/proc/208/stat", O_RDONLY) = -1 ENOENT
```

PID 205-208 はコンテナ内の PID だが、`/proc` は DevContainer の PID 空間を指しているため、これらのファイルが存在しない。

### 3. LREG トレースファイルからの発見（問題2）

`utsns="host"` の状態で、Oracle LREG のトレースファイル：

```
/opt/oracle/diag/rdbms/free/FREE/trace/FREE_lreg_105.trc:

pdb CDB$ROOT(1) Network -oracledefault-
  listener type local listener
  (ADDRESS=(PROTOCOL=TCP)(HOST=167ea3f6a488)(PORT=1521))
  status DOWN
  nse[0]=12541, nse[1]=12541
```

LREG が DevContainer のホスト名（`167ea3f6a488`）に解決される IP（`10.88.0.8`）に接続しようとするが、Oracle コンテナにはその IP のインターフェースが存在しない（`10.89.0.2` のみ）ため、接続が失敗する。

## PID namespaceの状態

### 修正前後で共通

- PID namespace inode: 異なる（正しく分離されている）
- mount namespace inode: 異なる（正しく分離されている）

```bash
DevContainer: pid:[4026532686]
コンテナ:      pid:[4026533374]
```

### 修正前の問題

procfsだけが親のものを継承していた：

```bash
DevContainer: 0:62 /proc
コンテナ:     0:62 /proc  ← 同じデバイス番号 = 同じprocfsインスタンス
```

### 修正後

procfsもコンテナ専用のものが作成される：

```bash
/proc が正しくマウントされ、コンテナのPID namespaceに対応している
```

## procfsの状態

### NSpid の確認

```bash
NSpid: 7621  15
     (親NS) (子NS)
```

PID namespaceは正しく階層化されているが、修正前は `/proc` が親のものだったため、PID 15 のディレクトリが `/proc` に存在しなかった。

## strace／runtimeログの結果

- mount / unshare システムコールの失敗は検出されなかった
- capability や seccomp の制約ではなかった
- 純粋に containers.conf の設定ミスだった

## 検証した設定一覧

| No. | DevContainer設定 | containers.conf | Oracle設定 | 結果 | 分かったこと |
|-----|-----------------|----------------|-----------|------|------------|
| 1 | 元の設定 | `/proc:/proc` あり | `pid: host` | ✅ 成功 | pid: host で回避可能だが副作用あり |
| 2 | 元の設定 | `/proc:/proc` あり | PID分離 | ❌ ORA-12547 | /proc が親のまま → ENOENT |
| 3 | `--privileged` | `/proc:/proc` あり | PID分離 | ❌ ORA-12547 | privileged でも解決しない |
| 4 | `--privileged` | `/proc:/proc` なし | PID分離 | ✅ 成功 | これが解決策 |

## 最小構成

### DevContainer 設定 (.devcontainer/devcontainer.json)

**検証済み構成**（Rebuild 後も動作確認済み）:

```json
{
  "runArgs": [
    "--privileged",
    "--ulimit=memlock=-1:-1"
  ]
}
```

**重要**: `--privileged` は必須です。`--device=/dev/fuse` や `--cap-add=SYS_ADMIN` では内部コンテナが procfs をマウントできません。

### Podman 設定 (~/.config/containers/containers.conf)

**重要: `/proc:/proc` を削除し、`utsns = "private"` を追加**

```ini
[containers]
default_sysctls = []
netns = "slirp4netns"
utsns = "private"
```

この設定は `.devcontainer/Containerfile` で自動的に適用されます：

```dockerfile
RUN sed -i \
      -e '/\/proc:\/proc/d' \
      -e '/^volumes = \[/d' \
      -e '/^\]/d' \
      -e '/^default_sysctls = \[\]/a netns = "slirp4netns"\nutsns = "private"' \
      /home/podman/.config/containers/containers.conf
```

### Oracle設定 (compose.yaml)

```yaml
services:
  oracle:
    image: docker.io/gvenzl/oracle-free:23-slim
    ports:
      - "11521:1521"
    environment:
      ORACLE_PASSWORD: oracle
    volumes:
      - oracle-data:/opt/oracle/oradata
    # pid: host は不要
    # security_opt は不要
    # cap_add は不要
```

## 必要な権限と根拠

### containers.conf の修正（必須）

**1. `/proc:/proc` の削除**:

- **何のため**: コンテナ固有の PID namespace に対応した procfs を正しくマウントするため
- **根拠**: `/proc:/proc` バインドマウントにより、すべてのコンテナが親の procfs を継承していた
- **影響**: これがないと Oracle が ORA-12547 で起動しない

**2. `utsns = "private"` の追加**:

- **何のため**: コンテナごとに固有のホスト名を持たせるため
- **根拠**: `/etc/containers/containers.conf` の `utsns="host"` により、すべてのコンテナが DevContainer のホスト名を共有していた
- **影響**: これがないと Oracle LREG がリスナーにサービスを登録できず、外部から接続できない

### DevContainer の権限

**`--privileged`**（必須）:

- **何のため**: 内部コンテナが procfs をマウントする権限を得るため
- **根拠**: `--cap-add=SYS_ADMIN` + `--security-opt=seccomp=unconfined` では不足（`mount 'proc' to 'proc': Operation not permitted` エラー）
- **検証結果**: Rebuild 後も `--privileged` が必要であることを確認

**`--ulimit=memlock=-1:-1`**:

- **何のため**: Oracle SGA 用のメモリロック制限解除
- **根拠**: Oracle の大容量共有メモリ要件

## 不要だった設定

### Oracle コンテナ側

- ❌ `pid: host` - PID namespace分離のまま動作可能
- ❌ `security_opt: seccomp=unconfined` - 不要
- ❌ `cap_add: SYS_ADMIN` - 不要

### podman-compose 起動オプション

- ❌ `--podman-run-args="--cgroups=no-conmon"` - 不要
- ❌ `--in-pod=false` - 不要

これらはすべて `/proc:/proc` バインドマウント問題を回避するための暫定策だった。

## 検証済み事項

### DevContainer Rebuild 検証完了

Rebuild 後に以下をすべて確認済み：

1. ✅ rootless Podman が正常に動作
2. ✅ overlay ストレージドライバーが使える
3. ✅ Oracle コンテナが正常に起動（ORA-12547 なし）
4. ✅ web コンテナから Oracle に接続できる
5. ✅ リスナーへのサービス登録が正常（status UP）
6. ✅ 再起動テストで 3 回連続成功
7. ✅ プロセス残存なし

### 解決した問題

**問題1（ORA-12547）**: `/proc:/proc` を削除することで解決

**問題2（外部接続不可）**: `utsns = "private"` を追加することで解決

両方の修正により、以下を達成：
- PID namespace 分離
- procfs が正しくマウント
- コンテナ固有のホスト名
- リスナーへのサービス登録成功
- web コンテナからの接続成功

## 再現手順

### 1. containers.conf を修正

**注意**: この設定は `.devcontainer/Containerfile` で自動的に適用されるため、手動で修正する必要はありません。

参考（Containerfile で自動適用される設定）:

```bash
cat > ~/.config/containers/containers.conf <<'EOF'
[containers]
default_sysctls = []
netns = "slirp4netns"
utsns = "private"
EOF
```

**重要**: `/proc:/proc` バインドマウントを含めないこと。`utsns = "private"` を必ず含めること。

### 2. compose.yaml を確認

`pid: host` がないことを確認：

```yaml
services:
  oracle:
    image: docker.io/gvenzl/oracle-free:23-slim
    # ...
    # pid: host は記載しない
```

### 3. Oracleを起動

```bash
podman-compose up -d
```

### 4. 確認

```bash
# コンテナ内のPIDと/procの一致を確認
podman exec <oracle-container> bash -c '
  MY_PID=$$
  echo "Bash PID: $MY_PID"
  ls -ld /proc/$MY_PID
  cat /proc/$MY_PID/stat | head -c 50
'

# Oracleログを確認
podman logs <oracle-container> | grep -E '(ORA-|READY)'
```

期待される結果：
- `/proc/<PID>` が存在する
- `DATABASE IS READY TO USE!` が表示される
- `ORA-12547` が出ない

### 5. 停止・再起動テスト

```bash
podman-compose down
podman-compose up -d
```

期待される結果：
- Oracleプロセスが残らない
- `ORA-01081` が出ない
- 2回目も正常に起動する

## ロールバック手順

問題が発生した場合、暫定的に `pid: host` で起動可能：

### 1. compose.yaml に追加

```yaml
services:
  oracle:
    pid: host
```

### 2. 起動オプションを追加

```bash
podman-compose \
  --podman-run-args="--cgroups=no-conmon" \
  --in-pod=false \
  up -d
```

### 3. 停止後のクリーンアップ

```bash
podman-compose down
pkill -9 -f oracle  # 残存プロセスを強制終了
podman unshare rm -rf /dev/shm/ora_*  # 共有メモリ削除
```

**注意**: これは一時的な回避策です。`pid: host` は副作用があるため、恒久的な解決策ではありません。

## 検証方法

### 1. 検証スクリプトの実行

すべての設定が正しいことを確認するには、検証スクリプトを実行します：

```bash
bash scripts/verify-oracle-pip.sh
```

期待される出力:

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

### 2. web コンテナからの接続確認

```bash
curl http://localhost:3200/api/employees
```

期待される出力:

```json
[{"ID":1,"NAME":"Tanaka Taro","DEPT":"Engineering","EMAIL":"tanaka@example.com"}...]
```

### 3. 再起動テスト

```bash
podman-compose down
sleep 5
podman-compose up -d
sleep 30
podman logs ai-devcontainer-template_oracle_1 | grep -E '(ORA-|READY)'
```

期待される出力:

```
DATABASE IS READY TO USE!
```

ORA-12547 や ORA-01081 が出ないことを確認。

## まとめ

### 根本原因（2件）

1. **問題1（ORA-12547）**: containers.conf の `/proc:/proc` バインドマウント
2. **問題2（外部接続不可）**: containers.conf の `utsns="host"` 継承

### 解決策

1. containers.conf から `/proc:/proc` を削除
2. containers.conf に `utsns = "private"` を追加

これらの修正は `.devcontainer/Containerfile` で自動的に適用されます。

### 結果

- ✅ `pid: host` なしで Oracle が正常動作
- ✅ PID namespace 分離
- ✅ procfs が正しくマウント
- ✅ コンテナ固有のホスト名
- ✅ リスナーへのサービス登録成功
- ✅ web コンテナからの接続成功
- ✅ プロセス残存なし
- ✅ 再起動安定性確認

### 永続化

DevContainer Rebuild 後も設定が永続化され、すべての検証に合格することを確認済み。
