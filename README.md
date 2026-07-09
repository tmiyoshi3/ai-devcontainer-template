# Oracle Free on Podman DevContainer

Podman-in-Podman環境でOracle Database Free 23cを動かすサンプルプロジェクト。

## 起動方法

```bash
# Oracle + Webアプリを起動
podman-compose --podman-run-args="--cgroups=no-conmon" --in-pod=false up -d

# 初回起動時のみ: リスナー登録
podman exec ai-devcontainer-template_oracle_1 bash -c \
  "echo 'ALTER SYSTEM SET local_listener='\''(ADDRESS=(PROTOCOL=TCP)(HOST=0.0.0.0)(PORT=1521))'\'' SCOPE=MEMORY; ALTER SYSTEM REGISTER;' | sqlplus -s / as sysdba"

# 停止
podman-compose --in-pod=false down
```

## 接続確認

```bash
# Webアプリ (http://localhost:3200)
curl http://localhost:3200/api/employees

# SQL*Plus
sqlplus system/oracle@localhost:11521/FREEPDB1
```

## 技術詳細

[research.md](research.md) に調査記録と技術的な背景を記載。

## 参考

- [DevContainerの説明](.devcontainer/README.md)
