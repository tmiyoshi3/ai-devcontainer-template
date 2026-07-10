# Oracle Free on Podman DevContainer

Podman-in-Podman環境でOracle Database Free 23cを動かすサンプルプロジェクト。

**rootless Podman-in-Podman環境で、PID namespace分離を維持したままOracleを起動できます。**

## 起動方法

```bash
# Oracle + Webアプリを起動（シンプル！）
podman-compose up -d

# 30秒ほど待つと "DATABASE IS READY TO USE!" になります
podman logs ai-devcontainer-template_oracle_1 | grep READY
```

## 停止方法

```bash
# コンテナを停止・削除（クリーンアップ不要！）
podman-compose down
```

**PID namespace分離により、コンテナ停止後にプロセスや共有メモリが残りません。**

## 接続確認

```bash
# 検証スクリプトで動作確認
./scripts/verify-oracle-pip.sh

# Webアプリ (http://localhost:3200)
curl http://localhost:3200/api/employees

# SQL*Plus (sysdba接続)
podman exec ai-devcontainer-template_oracle_1 bash -c '
export ORACLE_HOME=/opt/oracle/product/26ai/dbhomeFree
export PATH=$ORACLE_HOME/bin:$PATH
export ORACLE_SID=FREE
sqlplus / as sysdba
'
```

## 技術詳細

### 解決した問題

rootless Podman-in-Podman 環境で Oracle を起動する際、2 つの問題がありました：

#### 問題1: ORA-12547（Oracle が起動しない）

**原因**: `~/.config/containers/containers.conf` の誤った `/proc:/proc` バインドマウント設定により、コンテナ内の `/proc` が親の PID namespace を参照していました。

**解決策**: containers.conf から `/proc:/proc` を削除することで、crun が各コンテナに正しい procfs をマウントするようになりました。

#### 問題2: 外部接続不可（web コンテナから Oracle に接続できない）

**原因**: `/etc/containers/containers.conf` の `utsns="host"` 設定により、すべてのコンテナが DevContainer のホスト名を共有し、Oracle LREG がリスナーにサービスを登録できませんでした。

**解決策**: containers.conf に `utsns = "private"` を追加することで、各コンテナが固有のホスト名を持つようになり、リスナーへのサービス登録が正常に動作するようになりました。

詳細は以下を参照：
- [調査結果レポート](research/oracle-pip-investigation-report.md) - 両方の問題の詳細な分析
- [最小権限への削減](research/research3.md) - `--privileged` 削減の調査プロセス
- [検証ログ](research/research2-log.md) - 調査プロセスの完全な記録
- [初期調査](research/research.md) - 問題1 の発見

### 構成

- **DevContainer**: rootless Podman 環境（最小権限で起動）
  - 必要な capability: `SYS_ADMIN`, `NET_ADMIN`
  - `/proc` のマスク解除: `--security-opt=unmask=/proc/*`
  - `--privileged` は不要
- **Oracle**: 通常の PID namespace 分離（`pid: host` 不要）
- **procfs**: 各コンテナに専用の procfs が正しくマウント
- **隔離**: PID、mount、network、UTS namespace すべて分離
- **containers.conf**: `/proc:/proc` なし、`utsns = "private"` あり

### 検証項目

`./scripts/verify-oracle-pip.sh` で以下を自動確認：
- ✅ containers.conf の設定が正しい（`/proc:/proc` なし、`utsns = "private"` あり）
- ✅ PID namespace が分離されている
- ✅ `/proc/self` が正しい PID を指す
- ✅ `/proc/$$/stat` が読める
- ✅ Oracle が起動している
- ✅ リスナーが起動している
- ✅ データベースに接続できる
- ✅ ORA-12547, ORA-01081 エラーなし

## トラブルシューティング

### ORA-12547 が発生する場合

**通常は発生しません**。`.devcontainer/Containerfile` で containers.conf が自動的に正しく設定されます。

もし発生した場合は、containers.conf を確認してください：

```bash
# containers.conf を確認
cat ~/.config/containers/containers.conf

# 正しい設定:
[containers]
default_sysctls = []
netns = "slirp4netns"
utsns = "private"

# /proc:/proc があってはいけない
# utsns = "private" が必須
```

### web コンテナから Oracle に接続できない場合

**通常は発生しません**。`utsns = "private"` により各コンテナが固有のホスト名を持ち、リスナーへのサービス登録が正常に動作します。

接続確認:

```bash
# API エンドポイントをテスト
curl http://localhost:3200/api/employees

# リスナーの状態を確認
podman exec ai-devcontainer-template_oracle_1 bash -c '
export ORACLE_HOME=/opt/oracle/product/26ai/dbhomeFree
export PATH=$ORACLE_HOME/bin:$PATH
lsnrctl status | grep -A 5 "Services Summary"
'

# "Service FREE has 1 instance(s)" が表示されれば OK
```

## 参考

- [DevContainerの説明](.devcontainer/README.md)
- [Oracle調査レポート](research/oracle-pip-investigation-report.md)
- [最小権限への削減](research/research3.md)
- [検証スクリプト](scripts/verify-oracle-pip.sh)
