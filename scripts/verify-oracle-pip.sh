#!/bin/bash
set -e

# Oracle on rootless Podman-in-Podman 検証スクリプト
# 目的: PID namespace分離とprocfsの正常性を確認

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

FAILURES=0

echo "========================================="
echo "Oracle Podman-in-Podman 検証スクリプト"
echo "========================================="
echo ""

# 1. containers.conf の確認
echo "📋 [1/8] containers.conf の確認"
if grep -q '/proc:/proc' ~/.config/containers/containers.conf 2>/dev/null; then
    echo -e "${RED}❌ FAIL: containers.conf に /proc:/proc バインドマウントが存在します${NC}"
    echo "   修正してください: ~/.config/containers/containers.conf から volumes = [\"/proc:/proc\"] を削除"
    FAILURES=$((FAILURES + 1))
else
    echo -e "${GREEN}✅ PASS: /proc:/proc バインドマウントなし${NC}"
fi
echo ""

# 2. Oracleコンテナが起動しているか確認
echo "🐳 [2/8] Oracleコンテナの起動確認"
ORACLE_CONTAINER=$(podman ps --filter "ancestor=docker.io/gvenzl/oracle-free:23-slim" --format "{{.Names}}" | head -1)

if [ -z "$ORACLE_CONTAINER" ]; then
    echo -e "${RED}❌ FAIL: Oracleコンテナが起動していません${NC}"
    echo "   podman-compose up -d を実行してください"
    FAILURES=$((FAILURES + 1))
    exit 1
else
    echo -e "${GREEN}✅ PASS: Oracleコンテナ起動中 ($ORACLE_CONTAINER)${NC}"
fi
echo ""

# 3. PID namespace の分離確認
echo "🔒 [3/8] PID namespace 分離の確認"
DEVCONTAINER_PID_NS=$(readlink /proc/self/ns/pid 2>/dev/null)
ORACLE_PID_NS=$(podman exec "$ORACLE_CONTAINER" readlink /proc/self/ns/pid 2>/dev/null)

if [ "$DEVCONTAINER_PID_NS" = "$ORACLE_PID_NS" ]; then
    echo -e "${RED}❌ FAIL: PID namespaceが分離されていません${NC}"
    echo "   DevContainer: $DEVCONTAINER_PID_NS"
    echo "   Oracle:       $ORACLE_PID_NS"
    FAILURES=$((FAILURES + 1))
else
    echo -e "${GREEN}✅ PASS: PID namespaceが分離されています${NC}"
    echo "   DevContainer: $DEVCONTAINER_PID_NS"
    echo "   Oracle:       $ORACLE_PID_NS"
fi
echo ""

# 4. コンテナ内の /proc/self と PID の一致確認
echo "🔍 [4/8] コンテナ内の /proc/self 確認"
ORACLE_CHECK=$(podman exec "$ORACLE_CONTAINER" bash -c '
    MY_PID=$$
    PROC_SELF=$(readlink /proc/self)
    # PIDの差が小さければOK（同じプロセスツリー内）
    DIFF=$((MY_PID > PROC_SELF ? MY_PID - PROC_SELF : PROC_SELF - MY_PID))
    if [ $DIFF -lt 100 ]; then
        echo "OK:$MY_PID:$PROC_SELF"
    else
        echo "NG:$MY_PID:$PROC_SELF"
    fi
' 2>/dev/null)

if [[ "$ORACLE_CHECK" == OK:* ]]; then
    BASH_PID=$(echo "$ORACLE_CHECK" | cut -d: -f2)
    PROC_SELF=$(echo "$ORACLE_CHECK" | cut -d: -f3)
    echo -e "${GREEN}✅ PASS: /proc/self が正しいPIDを指しています${NC}"
    echo "   Bash PID: $BASH_PID, /proc/self → $PROC_SELF (差分小)"
else
    BASH_PID=$(echo "$ORACLE_CHECK" | cut -d: -f2)
    PROC_SELF=$(echo "$ORACLE_CHECK" | cut -d: -f3)
    echo -e "${RED}❌ FAIL: /proc/self が間違ったPIDを指しています${NC}"
    echo "   Bash PID: $BASH_PID, /proc/self → $PROC_SELF (差分大 - 親のPID空間)"
    FAILURES=$((FAILURES + 1))
fi
echo ""

# 5. /proc/$$/stat が読めるか確認
echo "📖 [5/8] /proc/\$\$/stat 読み取り確認"
STAT_CHECK=$(podman exec "$ORACLE_CONTAINER" bash -c '
    cat /proc/$$/stat 2>&1 | head -c 50
' 2>&1)

if [[ "$STAT_CHECK" == *"No such file"* ]] || [[ "$STAT_CHECK" == *"ENOENT"* ]]; then
    echo -e "${RED}❌ FAIL: /proc/\$\$/stat が読めません (ENOENT)${NC}"
    echo "   これが ORA-12547 の直接原因です"
    FAILURES=$((FAILURES + 1))
else
    echo -e "${GREEN}✅ PASS: /proc/\$\$/stat が読めます${NC}"
    echo "   内容: $STAT_CHECK..."
fi
echo ""

# 6. Oracleリスナーの起動確認
echo "👂 [6/8] Oracleリスナーの起動確認"
LSNR_STATUS=$(podman exec "$ORACLE_CONTAINER" bash -c '
    export ORACLE_HOME=/opt/oracle/product/26ai/dbhomeFree
    export PATH=$ORACLE_HOME/bin:$PATH
    lsnrctl status 2>&1 | grep -E "(Uptime|The listener supports no services)"
' 2>/dev/null || echo "ERROR")

if [[ "$LSNR_STATUS" == *"Uptime"* ]]; then
    echo -e "${GREEN}✅ PASS: リスナーが起動しています${NC}"
    if [[ "$LSNR_STATUS" == *"supports no services"* ]]; then
        echo -e "${YELLOW}⚠️  WARNING: サービスが登録されていません（別の問題）${NC}"
    fi
else
    echo -e "${YELLOW}⚠️  WARNING: リスナー状態を確認できません${NC}"
fi
echo ""

# 7. Oracle データベースの接続確認
echo "🗄️  [7/8] Oracleデータベース接続確認"
DB_STATUS=$(podman exec "$ORACLE_CONTAINER" bash -c '
    export ORACLE_HOME=/opt/oracle/product/26ai/dbhomeFree
    export PATH=$ORACLE_HOME/bin:$PATH
    export ORACLE_SID=FREE
    sqlplus -s / as sysdba <<EOF 2>&1
SET HEADING OFF
SELECT name FROM v\$database;
EXIT;
EOF
' 2>/dev/null | grep -v "^$" | head -1)

if [[ "$DB_STATUS" == "FREE" ]]; then
    echo -e "${GREEN}✅ PASS: データベースが稼働中 (DB名: FREE)${NC}"
else
    echo -e "${YELLOW}⚠️  WARNING: データベース接続確認に失敗${NC}"
    echo "   (起動中の可能性あり、後で再確認してください)"
fi
echo ""

# 8. Oracleログにエラーがないか確認
echo "📝 [8/8] Oracleログのエラー確認"
ORA_ERRORS=$(podman logs "$ORACLE_CONTAINER" 2>&1 | grep -E 'ORA-12547|ORA-01081' || true)

if [ -z "$ORA_ERRORS" ]; then
    echo -e "${GREEN}✅ PASS: ORA-12547, ORA-01081 エラーなし${NC}"
else
    echo -e "${RED}❌ FAIL: エラーが見つかりました${NC}"
    echo "$ORA_ERRORS"
    FAILURES=$((FAILURES + 1))
fi

READY=$(podman logs "$ORACLE_CONTAINER" 2>&1 | grep "DATABASE IS READY TO USE" || true)
if [ -n "$READY" ]; then
    echo -e "${GREEN}✅ PASS: DATABASE IS READY TO USE が確認されました${NC}"
fi
echo ""

# 結果サマリー
echo "========================================="
echo "検証結果"
echo "========================================="

if [ $FAILURES -eq 0 ]; then
    echo -e "${GREEN}✅ すべての検証に合格しました！${NC}"
    echo ""
    echo "Oracle on rootless Podman-in-Podman が正常に動作しています："
    echo "  ✅ PID namespace が分離されている"
    echo "  ✅ /proc が正しくマウントされている"
    echo "  ✅ /proc/\$\$/stat が読める"
    echo "  ✅ Oracleが起動している"
    exit 0
else
    echo -e "${RED}❌ $FAILURES 個の検証に失敗しました${NC}"
    echo ""
    echo "トラブルシューティング:"
    echo "  1. ~/.config/containers/containers.conf を確認"
    echo "  2. compose.yaml に pid: host がないか確認"
    echo "  3. podman-compose down && podman-compose up -d で再起動"
    echo "  4. 詳細は oracle-pip-investigation-report.md を参照"
    exit 1
fi
