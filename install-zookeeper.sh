#!/bin/bash
########################################################################
# ZooKeeper 3.8.0 一键部署脚本（支持任意奇数节点）
# 用法：sudo bash install-zookeeper.sh <MY_ID> <IP1> <IP2> <IP3> [IP4...]
# 完成后开放端口：2181(Client) / 8080(AdminServer) / 7000(Prometheus)
# 兼容：Amazon Linux 2023 / Rocky 9 / RHEL 9
########################################################################
set -euo pipefail

if [ "$#" -lt 4 ]; then
    echo "用法: $0 <MY_ID> <IP1> <IP2> <IP3> [IP4] [IP5] ..."
    echo "  MY_ID: 当前节点编号（从 1 开始）"
    echo "  IP:    所有节点的内网 IP（至少 3 个，建议奇数）"
    exit 1
fi

MY_ID="$1"; shift
NODE_IPS=("$@")
NODE_COUNT="${#NODE_IPS[@]}"

# 校验 MY_ID 是数字
case "${MY_ID}" in
    ''|*[!0-9]*) echo "错误: MY_ID 必须是数字"; exit 1 ;;
esac

if [ "${MY_ID}" -lt 1 ] || [ "${MY_ID}" -gt "${NODE_COUNT}" ]; then
    echo "错误: MY_ID 必须在 1 到 ${NODE_COUNT} 之间"; exit 1
fi

if [ "${NODE_COUNT}" -lt 3 ]; then
    echo "错误: 至少需要 3 个节点 IP"; exit 1
fi

if [ $((NODE_COUNT % 2)) -eq 0 ]; then
    echo "警告: 节点数为偶数(${NODE_COUNT})，ZK 建议奇数节点（3/5/7）以最大化容错"
fi

echo "=== ZooKeeper 3.8.0 部署 | myid=${MY_ID} | 集群共 ${NODE_COUNT} 节点 ==="

# 1. 系统准备
echo "[1/7] 安装 JDK 11 + 依赖..."
if java -version 2>&1 | grep -q '"11\.'; then
    echo "  JDK 11 已存在，跳过安装"
else
    if [ -f /etc/amazon-linux-release ]; then
        dnf install -y java-11-amazon-corretto-devel
    else
        dnf install -y java-11-openjdk-devel
    fi
fi
dnf install -y wget tar nc

# 2. 创建专用用户 & 目录
echo "[2/7] 创建 zookeeper 用户..."
id zookeeper &>/dev/null || useradd -m -s /bin/bash -d /var/lib/zookeeper zookeeper
mkdir -p /var/lib/zookeeper/{data,logs}
mkdir -p /var/log/zookeeper
chown -R zookeeper:zookeeper /var/lib/zookeeper /var/log/zookeeper

# 3. 下载 ZooKeeper
echo "[3/7] 下载 ZooKeeper 3.8.0..."
cd /opt
if [ ! -d "/opt/zookeeper" ]; then
    wget -q https://archive.apache.org/dist/zookeeper/zookeeper-3.8.0/apache-zookeeper-3.8.0-bin.tar.gz
    tar -xzf apache-zookeeper-3.8.0-bin.tar.gz
    mv apache-zookeeper-3.8.0-bin zookeeper
    rm -f apache-zookeeper-3.8.0-bin.tar.gz
fi
chown -R zookeeper:zookeeper /opt/zookeeper

cat > /etc/profile.d/zk.sh <<'PROFILE'
export ZOOKEEPER_HOME=/opt/zookeeper
export PATH=$PATH:$ZOOKEEPER_HOME/bin
PROFILE
source /etc/profile.d/zk.sh

# 4. 写入 myid
echo "[4/7] 写入 myid=${MY_ID}..."
echo "${MY_ID}" > /var/lib/zookeeper/data/myid
chown zookeeper:zookeeper /var/lib/zookeeper/data/myid

# 5. 生成 zoo.cfg
echo "[5/7] 生成 zoo.cfg（${NODE_COUNT} 节点）..."
cat > /opt/zookeeper/conf/zoo.cfg <<ZKCFG
tickTime=2000
initLimit=10
syncLimit=5
dataDir=/var/lib/zookeeper/data
dataLogDir=/var/lib/zookeeper/logs
clientPort=2181

ZKCFG

# 动态生成 server.X 行
for i in $(seq 1 "${NODE_COUNT}"); do
    echo "server.${i}=${NODE_IPS[$((i-1))]}:2888:3888" >> /opt/zookeeper/conf/zoo.cfg
done

cat >> /opt/zookeeper/conf/zoo.cfg <<ZKCFG

4lw.commands.whitelist=ruok,mntr,stat,srvr,conf,isro,cons,wchs,wchc,dirs,envi

admin.enableServer=true
admin.serverPort=8080

autopurge.snapRetainCount=5
autopurge.purgeInterval=24
maxClientCnxns=200
minSessionTimeout=4000
maxSessionTimeout=60000

metricsProvider.className=org.apache.zookeeper.metrics.prometheus.PrometheusMetricsProvider
metricsProvider.httpPort=7000
metricsProvider.exportJvmInfo=true
ZKCFG
chown zookeeper:zookeeper /opt/zookeeper/conf/zoo.cfg

# 6. JVM 参数
echo "[6/7] 配置 JVM..."
JAVA_HOME_PATH=$(dirname $(dirname $(readlink -f $(which java))))
cat > /opt/zookeeper/conf/java.env <<JVMCFG
export JAVA_HOME=${JAVA_HOME_PATH}
export ZOO_LOG_DIR=/var/log/zookeeper
export ZOOPIDFILE=/run/zookeeper/zookeeper.pid
export SERVER_JVMFLAGS="-Xms4g -Xmx4g -Xmn2g \
  -XX:+UseG1GC \
  -XX:MaxGCPauseMillis=50 \
  -XX:+HeapDumpOnOutOfMemoryError \
  -XX:HeapDumpPath=/var/log/zookeeper/oom.hprof \
  -Dzookeeper.fsync.warningthresholdms=50"
JVMCFG

# 7. systemd 服务
echo "[7/7] 创建 systemd 服务..."
cat > /etc/systemd/system/zookeeper.service <<UNIT
[Unit]
Description=Apache ZooKeeper
After=network.target

[Service]
Type=forking
User=zookeeper
Group=zookeeper
RuntimeDirectory=zookeeper
Environment="JAVA_HOME=${JAVA_HOME_PATH}"
Environment="ZOO_LOG_DIR=/var/log/zookeeper"
ExecStartPre=+/bin/chown -R zookeeper:zookeeper /opt/zookeeper
ExecStartPre=+/bin/chown -R zookeeper:zookeeper /var/lib/zookeeper
ExecStartPre=+/bin/chown -R zookeeper:zookeeper /var/log/zookeeper
ExecStart=/opt/zookeeper/bin/zkServer.sh start
ExecStop=/opt/zookeeper/bin/zkServer.sh stop
Restart=on-failure
RestartSec=10
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable zookeeper
systemctl start zookeeper

echo ""
echo "=== 部署完成 ==="
echo "  myid:        ${MY_ID}/${NODE_COUNT}"
echo "  Client:      :2181"
echo "  AdminServer: :8080"
echo "  Prometheus:  :7000"
echo ""
echo "  验证: echo ruok | nc -q 1 127.0.0.1 2181"
echo "  注意: 第一台启动后会等其他节点，属正常现象"
