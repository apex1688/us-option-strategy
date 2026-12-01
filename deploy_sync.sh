#!/usr/bin/env bash
# us-option-strategy → warroom 8766 发布同步器
#
# 职责: 拉取上游 apex1688/us-option-strategy → 校验产物完整性 → 原子发布到
#       /var/www/usoption (8766 的 /usoption/ 路由根)。
#
# 与 aoying 版 deploy_sync.sh 的关键差异(2026-12-01):
#   1. **数据由上游 GitHub Actions 采集**, 本机只 pull 不采集
#      (Yahoo Finance 实测 429 限流, 本机采集不可靠) ⇒ 零采集风险。
#   2. **上游每 30 分钟提交一次**(交易时段), 而页面自带 75 分钟陈旧门限
#      (assets/app.js:79 `st = (st.open && age>75)` ⇒ 挂「⚠️ 数据没有按时更新」黄标)
#      ⇒ 同步周期必须 < 75 分钟。timer 定在 :10/:40(相位对齐上游 :05/:35 的提交,
#      延迟 5 分钟, 数据龄最大 ~35 分钟, 留 40 分钟余量)。
#   3. **上游无新提交时直接 exit 0 跳过发布**(aoying 版是幂等发布)。
#      本脚本若每次都做目录切换, 48 次/天各有一个 404 窗口 ⇒ 这里短路掉。
#
# 运维铁律对齐(AGENTS.md):
#   - 先备份再写; 校验后才发布; 原子替换; 失败非 0 退出; 不吞异常。
#
# 用法:
#   ./deploy_sync.sh            # 拉取 + 校验 + 发布
#   ./deploy_sync.sh --no-pull  # 不拉取, 只发布当前工作区(用于本地构建后发布)
#   ./deploy_sync.sh --force    # 忽略"无新提交"短路, 强制重新发布
set -uo pipefail

REPO=/mnt/apex20260930/apps/us-option-strategy
WEBROOT=/var/www/usoption
BACKUP=/var/www/.usoption.prev
STAGE=/var/www/.usoption.stage
LOG_TAG=usoption-deploy

log(){ echo "[$(date '+%F %T')] [$LOG_TAG] $*"; }
die(){ log "FAIL: $*"; exit 1; }

PULL=1
FORCE=0
for a in "$@"; do
  case "$a" in
    --no-pull) PULL=0 ;;
    --force)   FORCE=1 ;;
  esac
done

# --- 代理: 直连 GitHub 不通, 统一走 .19 Resin ---
export HTTPS_PROXY=http://192.168.0.19:2268
export HTTP_PROXY=http://192.168.0.19:2268
export GIT_TERMINAL_PROMPT=0

# --- 1. 拉取上游 ---
# ⚠️ 用 fetch + rebase 而非 `pull --ff-only`: 本仓若领先 origin/main(本地有改动),
#   上游前进即分叉 ⇒ pull --ff-only 必然 "fatal: 无法快进"(128) ⇒ 定时任务永久失败。
#   (aoying 站已真实踩过此坑并修复, 见其 deploy_sync.sh 提交说明。)
#   冲突时 abort 并 die: 保持生产版本不变, 让人工介入, 不带病发布。
if [ "$PULL" = "1" ]; then
  cd "$REPO" || die "repo 不存在: $REPO"
  before=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)
  log "拉取上游 (before=$before)..."
  if ! git fetch origin main >> /tmp/${LOG_TAG}.log 2>&1; then
    die "git fetch 失败(详见 /tmp/${LOG_TAG}.log); 保留当前生产版本不变"
  fi
  upstream=$(git rev-parse --short origin/main 2>/dev/null || echo unknown)
  if git merge-base --is-ancestor origin/main HEAD 2>/dev/null; then
    if [ "$FORCE" != "1" ]; then
      log "上游无新提交 (origin/main=$upstream), 跳过发布"
      exit 0
    fi
    log "上游无新提交 (origin/main=$upstream), 但指定 --force, 继续发布"
  else
    log "上游已前进到 $upstream, rebase 本地提交到其上..."
    if git rebase origin/main >> /tmp/${LOG_TAG}.log 2>&1; then
      log "rebase 成功 (after=$(git rev-parse --short HEAD))"
    else
      git rebase --abort >> /tmp/${LOG_TAG}.log 2>&1 || true
      die "rebase 冲突(已 abort, 工作区已复原); 需人工处理后重跑。详见 /tmp/${LOG_TAG}.log"
    fi
  fi
fi

# --- 2. 构建暂存目录 ---
# 用**白名单复制**(aoying 同款): 结构上不可能带入 .git/ 或 scripts/ 等源码目录。
log "构建暂存目录 $STAGE ..."
rm -rf "$STAGE" || die "清空暂存目录失败: $STAGE"
mkdir -p "$STAGE/assets" || die "建暂存目录失败"
for f in index.html data.json fundamentals.json holdings.json notes.json og.png .nojekyll; do
  [ -f "$REPO/$f" ] && cp -a "$REPO/$f" "$STAGE/$f"
done
[ -d "$REPO/assets" ] && cp -a "$REPO/assets/." "$STAGE/assets/"
[ -f "$STAGE/index.html" ] || die "上游缺 index.html, 拒绝发布"

# --- 3. 校验(发布前硬门禁) ---
# 校验项逐条挂到前端实际消费点上(assets/app.js / index.html):
#   - app.js:255 fetch('data.json') 后 json()
#   - app.js:256 `if(!d||!Array.isArray(d.items))throw` ⇒ items 必须存在且是数组
#     (**app.js:257 只兜底了 d.crypto, 没兜底 d.items** ⇒ items 缺失 = 整页失败)
#   - app.js:76 new Date(DATA.updated_utc).getTime() ⇒ 必须是可解析的 ISO8601
#   - app.js:83 渲染 DATA.session / DATA.price_asof / updated_sgt
log "校验暂存产物..."
python3 - "$STAGE" <<'PY'
import json, os, sys, datetime
root = sys.argv[1]
errs, warns = [], []

def need(cond, msg):
    if not cond: errs.append(msg)

# 3.1 静态资源(index.html 同步引用, 缺则整页无数据/无样式)
for p in ['assets/app.js', 'assets/site.css']:
    fp = os.path.join(root, p)
    need(os.path.isfile(fp) and os.path.getsize(fp) > 0, f'缺静态资源 {p}')

# 3.2 data.json —— 前端唯一的核心数据源
dp = os.path.join(root, 'data.json')
if not os.path.isfile(dp):
    errs.append('缺 data.json')
else:
    try:
        d = json.load(open(dp, encoding='utf-8'))
    except Exception as e:
        errs.append(f'data.json 解析失败: {e}')
        d = None
    if d is not None:
        need(isinstance(d.get('items'), list),
             'data.json.items 缺失或非数组 ⇒ app.js:256 抛错 ⇒ 整页"数据加载失败"')
        need(len(d.get('items') or []) > 0, 'data.json.items 为空数组(上游异常?)')
        # updated_utc 必须能被 new Date() 解析(app.js:76)
        u = d.get('updated_utc')
        need(isinstance(u, str) and u, 'data.json.updated_utc 缺失')
        age_min = None
        if isinstance(u, str) and u:
            try:
                ts = datetime.datetime.fromisoformat(u.replace('Z', '+00:00')).timestamp()
                age_min = (datetime.datetime.now(datetime.timezone.utc).timestamp() - ts) / 60
            except Exception as e:
                errs.append(f'data.json.updated_utc 不可解析(app.js:76 ⇒ age=NaN ⇒ 陈旧判定失效): {e}')
        # 状态行字段(app.js:83)
        for k in ('updated_sgt', 'price_asof', 'session'):
            need(d.get(k), f'data.json.{k} 缺失(app.js:83 渲染状态行)')
        # crypto: app.js:257 会兜底 items, 但 crypto 若是标量则后续访问会炸
        c = d.get('crypto')
        if c is not None and not isinstance(c, dict):
            errs.append('data.json.crypto 非对象(app.js:257 兜底只处理 dict.items)')
        # 新鲜度: **仅在美股交易时段**判定陈旧。
        # 页面自身的门限(app.js:79)是 `st.open && age>75` ⇒ st.open 由市场时段决定,
        # 盘后/周末页面本来就不挂黄标; 若我们不看时段就告警, 会在每个非交易时段
        # 刷无意义的告警(实测: 盘后 data.json 天然 229 分钟旧)。
        # 故此处复用页面的时段口径(ET 9:30-16:00, 周一至周五)。
        if age_min is not None:
            try:
                et = datetime.datetime.now(datetime.timezone.utc).astimezone(
                    datetime.timezone(datetime.timedelta(hours=-4)))  # ET(夏令时)
                et_min = et.hour * 60 + et.minute
                in_session = (et.weekday() < 5) and (570 <= et_min < 960)  # 9:30-16:00
            except Exception:
                in_session = False
            if in_session and age_min > 90:
                warns.append(f'data.json 陈旧 {age_min:.0f} 分钟(盘中, 页面 75 分钟会挂黄标)')
            elif age_min > 90:
                print(f'  提示: data.json 已 {age_min:.0f} 分钟未更新(当前非美股交易时段, 正常)')
        # 统计
        print(f'  校验: items={len(d.get("items") or [])} '
              f'crypto_items={len((d.get("crypto") or {}).get("items") or [])} '
              f'pool={d.get("pool_size")} passed={d.get("passed")} '
              f'avg_ann={d.get("avg_ann")} updated={u}'
              + (f' age={age_min:.0f}min' if age_min is not None else ''))

# 3.3 其余 json: 可解析即可。**不校验非空** —— notes.json 实测是 {} (3 字节),
#     且这三个文件当前未被前端引用, 写"必须非空"会导致永远失败。
for f in ['fundamentals.json', 'holdings.json', 'notes.json']:
    fp = os.path.join(root, f)
    if not os.path.isfile(fp):
        warns.append(f'缺 {f}(当前前端未引用, 不阻断)')
        continue
    try:
        json.load(open(fp, encoding='utf-8'))
    except Exception as e:
        warns.append(f'{f} 解析失败: {e}')

# 3.4 og.png magic bytes(仅社交卡片用, 浏览器不加载 ⇒ 只告警)
op = os.path.join(root, 'og.png')
if not os.path.isfile(op):
    warns.append('缺 og.png(仅影响社交分享卡)')
else:
    with open(op, 'rb') as fh:
        if fh.read(4) != b'\x89PNG':
            warns.append('og.png 不是合法 PNG')

# 3.5 安全硬门: 发布根不得含 .git/
for dp, dns, fns in os.walk(root):
    if '.git' in dns:
        errs.append(f'发布根含 .git/: {dp} —— 仓库元数据外泄')
        break

for w in warns: print(f'  WARN: {w}')
if errs:
    print('校验失败:'); [print('  -', e) for e in errs]; sys.exit(1)
print('  校验全部通过')
PY
[ $? -ne 0 ] && die "产物校验未通过, 拒绝发布(生产站保持原状)"

# --- 4. 原子发布(备份旧版 → 切换) ---
log "发布到 $WEBROOT ..."
if [ -d "$WEBROOT" ]; then
  rm -rf "$BACKUP" 2>/dev/null
  mv "$WEBROOT" "$BACKUP" || die "备份旧版失败, 中止发布"
fi
mv "$STAGE" "$WEBROOT" || { [ -d "$BACKUP" ] && mv "$BACKUP" "$WEBROOT"; die "切换新版本失败, 已回滚"; }
chmod -R a+rX "$WEBROOT" 2>/dev/null
log "发布完成: $(find "$WEBROOT" -type f | wc -l) 个文件"

# --- 5. 发布后自检(走真实 8766) ---
AUTH=$(head -1 /mnt/apex20260930/ops/skill-packs/warroom/run/warroom_auth.txt 2>/dev/null || true)
if [ -n "$AUTH" ]; then
  sleep 1
  for u in "/usoption/" "/usoption/data.json"; do
    code=$(curl -s -o /dev/null -w '%{http_code}' -u "$AUTH" "http://127.0.0.1:8766$u" || echo 000)
    [ "$code" = "200" ] || die "发布后自检失败: $u 返回 $code (可用 $BACKUP 回滚)"
  done
  log "发布后自检通过: /usoption/ = 200, /usoption/data.json = 200"
else
  log "WARN: 未读到 warroom 凭证, 跳过 HTTP 自检"
fi

# 清理上一版备份(保留最近一版即可)
[ -d "$BACKUP" ] && rm -rf "$BACKUP" 2>/dev/null
log "DONE"
exit 0
