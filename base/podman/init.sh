#!/usr/bin/env bash
# base 组初始化: 新机器 / 新 podman machine 上一键引导到可用 (幂等, 可重复执行)
# 用法: ./init.sh
# 流程:
#   1) podman machine 检查: 没有则打印建机命令后退出; 有但未运行则 start
#   2) .env 检查: 缺失则从 .env.example 复制, 提示补密钥后退出
#   3) compose up -d (数据卷非 external, 缺卷自动建空卷, 服务首启按 .env 初始化)
#   4) 等健康检查通过 (首启含拉镜像, 超时 300s)
#   5) 幂等补建 pg 附加库 db_light_kb (light-kb 用)
#   6) 打印连接信息
# 带数据迁机器不走本脚本: 旧机 podman volume export -> 新机 podman volume import, 再 up
set -uo pipefail
cd "$(dirname "$0")"

die() { echo "错误: $*" >&2; exit 1; }

# ---- 1) podman / machine 检查 ----
command -v podman >/dev/null 2>&1 || die "未找到 podman, 先安装: brew install podman"

if ! podman info >/dev/null 2>&1; then
  if [ "$(podman machine list 2>/dev/null | tail -n +2 | grep -c .)" -eq 0 ]; then
    echo "没有 podman machine, 按当前规格 (projects: libkrun 4C/6G/60G) 先执行:"
    echo "  podman machine init --now --vm-type libkrun --cpus 4 --memory 6144 --disk-size 60 projects"
    exit 1
  fi
  echo ">> podman machine 未运行, 启动中"
  podman machine start || die "machine 启动失败"
fi

# ---- 2) .env 检查 ----
if [ ! -f .env ]; then
  cp .env.example .env
  echo "已从 .env.example 生成 .env, 请确认其中的账号密码后重新执行: $0"
  exit 1
fi

# ---- 3) 启动 ----
echo ">> podman compose up -d"
podman compose up -d || die "compose up 失败"

# ---- 4) 等健康检查 (首启含拉镜像, 放宽到 300s) ----
echo ">> 等待健康检查 (postgres / mysql healthy, redis up)"
i=0
while [ "$i" -lt 150 ]; do
  ok=1
  for svc in base-postgres base-mysql; do
    st=$(podman ps --filter "name=$svc" --format '{{.Status}}' 2>/dev/null | head -n1)
    case "$st" in *"healthy"*) ;; *) ok=0 ;; esac
  done
  st=$(podman ps --filter "name=base-redis" --format '{{.Status}}' 2>/dev/null | head -n1)
  case "$st" in Up*) ;; *) ok=0 ;; esac
  [ "$ok" = 1 ] && break
  sleep 2; i=$((i + 1))
done
if [ "$ok" != 1 ]; then
  echo "健康等待超时 (300s), 排查: podman compose ps;  podman logs base-postgres"
  exit 1
fi
echo "服务健康: postgres / mysql / redis"

# ---- 5) 幂等补建 pg 附加库 (镜像首启只建 POSTGRES_DB, 其他项目库在这里补) ----
pg_user=$(grep -E '^POSTGRES_USER=' .env | cut -d= -f2 | tr -d '"')
pg_db=$(grep -E '^POSTGRES_DB=' .env | cut -d= -f2 | tr -d '"')
pg_user=${pg_user:-admin}; pg_db=${pg_db:-db_default}
if ! podman compose exec -T postgres psql -U "$pg_user" -d "$pg_db" -tAc \
  "SELECT 1 FROM pg_database WHERE datname='db_light_kb'" 2>/dev/null | grep -q 1; then
  podman compose exec -T postgres psql -U "$pg_user" -d "$pg_db" -c \
    "CREATE DATABASE db_light_kb OWNER admin" \
    && echo "已建 pg 附加库: db_light_kb (owner admin, light-kb 用)"
else
  echo "pg 附加库已存在: db_light_kb"
fi

# ---- 6) 连接信息 ----
pg_port=$(grep -E '^POSTGRES_PORT=' .env | cut -d= -f2 | tr -d '"')
mysql_port=$(grep -E '^MYSQL_PORT=' .env | cut -d= -f2 | tr -d '"')
redis_port=$(grep -E '^REDIS_PORT=' .env | cut -d= -f2 | tr -d '"')
echo
echo "初始化完成, 账号密码见 .env (host 视角):"
echo "  pg:    127.0.0.1:${pg_port:-5432}"
echo "  mysql: 127.0.0.1:${mysql_port:-3306} (root 免密)"
echo "  redis: 127.0.0.1:${redis_port:-6379}"
echo "  其他 compose 分组的容器改用 host.containers.internal:<port>"
echo "日常启停用 ./mw.sh"
