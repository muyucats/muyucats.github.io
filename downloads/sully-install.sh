#!/data/data/com.termux/files/usr/bin/bash
# 身体感知 Termux 一键安装 v0.2.3 · 三猫山大王
# 上游 Body Sense Bridge：金鱼蓝 (Inary) × 暖永恒 (Warmie)，MIT。
# 本脚本仅在 Android Termux 运行，账号授权由本人完成，默认不创建任何公网连接。
set -Eeuo pipefail
umask 077
say() { printf '\n%s\n' "$*"; }
if [[ -z "${PREFIX:-}" ]] || ! command -v pkg >/dev/null; then
  say '请在 Android Termux 中执行此文件（不是 Windows / 普通 Linux）。'; exit 1
fi
APP="$HOME/sully-body-sense-oneclick"
BASE="$HOME/body-sense-bridge"
LAUNCH="$PREFIX/bin/sully-body"
PIN='7db3173572a22d23e39a9d9fa7da50380587d13f'
REPO='https://github.com/Inary99-Warmie/body-sense-bridge.git'
if [[ -e "$LAUNCH" ]] && ! grep -Fq 'sully-body one-click launcher' "$LAUNCH"; then
  say '已有同名 sully-body 命令，安装器不会覆盖。请先检查该文件。'; exit 1
fi
if [[ -d "$APP/run.lock" ]]; then
  say '检测到常驻服务锁；请停止原服务后再重新安装。'; exit 1
fi
say '=== 身体感知 · 一键安装 ==='
say '将从 Termux 软件源安装依赖，并从固定 GitHub 提交安装上游采集端；不会修改现有软件源，不会建立公网隧道。'
say '安装可能持续数分钟至更久，请保持 Termux 前台、屏幕亮着。'
read -r -p '开始安装？[Y/n] ' go || exit 1
[[ ! "$go" =~ ^[Nn]$ ]] || { say '已取消。'; exit 0; }
# Mark a new configuration before bootstrap, including incomplete installs.
NEW=0
[[ -e "$BASE/config.json" || -e "$BASE/keyring.json" || -e "$BASE/poll.py" ]] || NEW=1
if [[ -x "$BASE/venv/bin/python" && -f "$BASE/poll.py" && -f "$BASE/run.sh" && -f "$BASE/config.json" ]] && "$BASE/venv/bin/python" -c 'import keyring,httpx,platformdirs; from mi_fitness_mcp.adapters.mi_fitness_cloud import MiFitnessCloudAdapter' >/dev/null 2>&1; then
  say '[1/4] 已有可用采集端，保留现有版本及登录状态。'
else
  # Never reinstall over a previously configured installation without permission.
  if [[ "$NEW" == 0 ]]; then
    say '发现已有或部分安装的采集端。继续可能更新其程序文件，但会保留现有 config.json / keyring.json。'
    read -r -p '确认停止原服务并修复安装？[y/N] ' repair || exit 1
    [[ "$repair" =~ ^[Yy]$ ]] || exit 1
  fi
  say '[1/4] 安装依赖和上游采集端。'
  pkg update -y
  pkg install -y git python
  STAGE=$(mktemp -d "$HOME/.sully-install.XXXXXX")
  trap 'rm -rf -- "$STAGE"' EXIT
  git -C "$STAGE" init -q
  git -C "$STAGE" remote add origin "$REPO"
  git -C "$STAGE" fetch --depth=1 origin "$PIN"
  git -C "$STAGE" checkout --detach -q FETCH_HEAD
  [[ "$(git -C "$STAGE" rev-parse HEAD)" == "$PIN" ]] || { say '上游版本校验失败。'; exit 1; }
  (
    cd "$STAGE/termux"
    # Keep this configuration local to this install; do not modify pip's global settings.
    export USE_TUNA_TERMUX=0
    export PIP_INDEX_URL="${PIP_INDEX_URL:-https://pypi.org/simple}"
    export PIP_EXTRA_INDEX_URL="https://termux-user-repository.github.io/pypi/"
    export PIP_ONLY_BINARY=:all:
    # Reuse a working Android wheel pair, preventing dependency resolution from replacing it.
    if [[ -x "$BASE/venv/bin/python" ]] && "$BASE/venv/bin/python" -c 'import pydantic,pydantic_core; print("pydantic=="+pydantic.__version__); print("pydantic-core=="+pydantic_core.__version__)' > "$STAGE/installed-constraints.txt" 2>/dev/null; then
      export PIP_CONSTRAINT="$STAGE/installed-constraints.txt"
      say '已发现可用的 Pydantic 预编译依赖，将保留现有版本。'
      cat "$PIP_CONSTRAINT"
    fi
    say '使用 Termux 社区预编译 wheel，禁止 pip 自动回退到源码编译。若没有兼容依赖会直接报错。'
    if ! bash bootstrap.sh; then
      say '安装未完成：请保留现有虚拟环境并发送最后几行错误（不要发送登录链接或凭据）。'
      exit 1
    fi
  )
fi
[[ -x "$BASE/venv/bin/python" && -f "$BASE/poll.py" && -f "$BASE/config.json" ]] || { say '采集端安装未完成，请检查提示后重试。'; exit 1; }
say '[2/4] 安装本地适配器与中文菜单。'
mkdir -p "$APP"
chmod 700 "$APP"
cat > "$APP/sully_bridge.py.tmp" <<'__SULLY_BRIDGE_021__'
#!/usr/bin/env python3
"""SullyOS 专用本地快照适配器，三猫山大王。

灵感及技术参考：小红书 @既视感小姐（金鱼蓝）的小米手环工具。
采集端：Body Sense Bridge（金鱼蓝 Inary × 暖永恒 Warmie）。
复用 Body Sense Bridge 的 Schema v2 状态文件，不自行登录小米，不读取 keyring。
默认仅本地导出；只读 HTTP 服务须显式启动、仅监听回环且鉴权。
"""
import argparse
import datetime as dt
import hmac
import json
import math
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path.home() / "body-sense-bridge"
CONFIG = ROOT / "config.json"
DEFAULT_STATE = Path.home() / "storage/shared/body-sense-bridge/state.json"
PRIVATE_STATE = ROOT / "sully-state"
TOKEN_FILE = ROOT / "sully-http-token"
MAX_SOURCE = 4 * 1024 * 1024
TIME = re.compile(r"\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|[+-]\d{2}:\d{2})?")
DATE = re.compile(r"\d{4}-\d{2}-\d{2}")


def obj(value):
    return value if isinstance(value, dict) else {}


def number(value, minimum, maximum):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    if not minimum <= value <= maximum or not math.isfinite(value):
        return None
    return round(value, 1)


def timestamp(value):
    if not isinstance(value, str) or not TIME.fullmatch(value):
        return None
    try:
        dt.datetime.fromisoformat(value)
    except ValueError:
        return None
    return value.replace(" ", "T")


def day(value):
    if not isinstance(value, str) or not DATE.fullmatch(value):
        return None
    try:
        dt.date.fromisoformat(value)
    except ValueError:
        return None
    return value


def fields(raw, limits):
    raw = obj(raw)
    return {key: number(raw.get(key), *bounds) for key, bounds in limits.items()}


def sanitize(raw):
    """白名单映射。输出保持上游 schema/source，便于 App 与源码文件共用解析器。"""
    raw = obj(raw)
    if raw.get("schema") != 2 or raw.get("source") != "body-sense-bridge":
        raise ValueError("不是 Body Sense Bridge Schema v2 的 state.json")
    updated = timestamp(raw.get("updated_at"))
    if not updated:
        raise ValueError("缺少有效的采集时间")
    if dt.datetime.fromisoformat(updated).timestamp() > dt.datetime.now().timestamp() + 600:
        raise ValueError("采集时间在未来，请检查设备时钟")
    heart = fields(raw.get("heart_rate"), {
        "bpm": (1, 300), "resting_bpm_today": (1, 300),
        "today_min": (1, 300), "today_max": (1, 300), "today_avg": (1, 300),
    })
    heart["timestamp"] = timestamp(obj(raw.get("heart_rate")).get("timestamp"))
    spo2 = fields(raw.get("spo2"), {"value": (1, 100)})
    spo2["timestamp"] = timestamp(obj(raw.get("spo2")).get("timestamp"))
    stress = fields(raw.get("stress"), {"value": (0, 100)})
    stress["timestamp"] = timestamp(obj(raw.get("stress")).get("timestamp"))
    sl = obj(raw.get("sleep_last_night"))
    sleep = fields(sl, {"duration_minutes": (0, 2880), "time_asleep_minutes": (0, 2880), "sleep_score": (0, 100)})
    sleep.update(start_at=timestamp(sl.get("start_at")), end_at=timestamp(sl.get("end_at")))
    sleep["stages"] = fields(sl.get("stages"), {"deep": (0, 2880), "light": (0, 2880), "rem": (0, 2880)})
    process = obj(sl.get("process"))
    sleep["process"] = {
        "hrv": fields(process.get("hrv"), {"avg": (0, 1000)}),
        "awake_count": number(process.get("awake_count"), 0, 1000),
    }
    activity = fields(raw.get("today_activity"), {"steps": (0, 200000), "distance_m": (0, 1000000), "active_minutes": (0, 1440)})
    activity["date"] = day(obj(raw.get("today_activity")).get("date")) or updated[:10]
    workouts = raw.get("workouts_today")
    workouts = [fields(item, {"duration_minutes": (0, 2880)}) for item in workouts[:100]] if isinstance(workouts, list) else None
    sync = obj(raw.get("sync"))
    failed = sync.get("failed")
    count = len(failed) if isinstance(failed, list) else number(sync.get("failed_count"), 0, 1000)
    return {
        "schema": 2, "source": "body-sense-bridge", "updated_at": updated,
        "heart_rate": heart, "spo2": spo2, "stress": stress,
        "sleep_last_night": sleep, "today_activity": activity, "workouts_today": workouts,
        "sync": {"ok": sync.get("ok") if isinstance(sync.get("ok"), bool) else None, "failed_count": count},
    }


def read_json(path):
    with path.open("rb") as handle:
        data = handle.read(MAX_SOURCE + 1)
    if len(data) > MAX_SOURCE:
        raise ValueError("文件超出 4 MB 限制")
    return json.loads(data)


def snapshot_path(override):
    if override is not None:
        return Path(override).expanduser()
    if CONFIG.exists():
        config = obj(read_json(CONFIG))
        directory = config.get("state_dir")
        if isinstance(directory, str) and directory:
            return Path(os.path.expandvars(directory)).expanduser() / "state.json"
    return DEFAULT_STATE


def snapshot_bytes(path):
    sanitized = sanitize(read_json(path))
    return json.dumps(sanitized, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode("utf-8")


def private_write(path, data, exclusive=False):
    """POSIX 文件仅属主可读写；写入失败不留下半份目标文件。"""
    if exclusive:
        with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as handle:
            handle.write(data)
        return
    temporary = path.with_name("." + path.name + "." + secrets.token_hex(8))
    try:
        with os.fdopen(os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as handle:
            handle.write(data)
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def configure():
    """显式 opt-in：给仅用于糯米机的安装配置离线 file_only 模式。"""
    if not CONFIG.is_file():
        raise ValueError("请先完成原项目 Termux 安装")
    current = read_json(CONFIG)
    if not isinstance(current, dict):
        raise ValueError("原项目 config.json 格式异常")
    backup = ROOT / ("config.sully-backup-" + secrets.token_hex(4) + ".json")
    private_write(backup, CONFIG.read_bytes(), exclusive=True)
    PRIVATE_STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    PRIVATE_STATE.chmod(0o700)
    current["state_dir"] = str(PRIVATE_STATE)
    current["wake_mode"] = "file_only"
    current["enable_local_notify_on_high"] = False
    current["poll_interval_minutes"] = 15
    for key in ("weather", "notify_server", "random_checkin"):
        current[key] = {**obj(current.get(key)), "enabled": False}
    # 原项目仍可能读取其他健康维度，但本适配器从不导出它们。
    private_write(CONFIG, (json.dumps(current, ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
    print("已配置 file_only，本地快照目录：" + str(PRIVATE_STATE))
    print("原配置备份：" + str(backup))
    print("请重启原项目常驻脚本。旧共享目录不会自动删除。")


def serve(path, port, allowed_origins=()):
    """只读回环接口；API v3 须经用户自管的 HTTPS 网关接入。"""
    if not TOKEN_FILE.exists():
        ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
        private_write(TOKEN_FILE, secrets.token_urlsafe(32).encode("ascii"), exclusive=True)
    TOKEN_FILE.chmod(0o600)
    token = TOKEN_FILE.read_text(encoding="ascii").strip()
    if not re.fullmatch(r"[A-Za-z0-9_-]{32,128}", token):
        raise ValueError("本机测试令牌格式异常")
    expected = ("Bearer " + token).encode("ascii")
    origins = frozenset(allowed_origins)
    for origin in origins:
        if not re.fullmatch(r"https://[a-zA-Z0-9.-]+", origin):
            raise ValueError("浏览器来源必须是完整 HTTPS origin（不含路径或通配符）")

    class Handler(BaseHTTPRequestHandler):
        def respond(self, status, body):
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            origin = self.headers.get("Origin")
            if origin in origins:
                self.send_header("Access-Control-Allow-Origin", origin)
                self.send_header("Vary", "Origin")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            # 不记录 URL、令牌和健康数据。
            return

        def do_GET(self):
            supplied = self.headers.get("Authorization", "").encode("utf-8", errors="replace")
            # 默认不开 CORS；只允许显式登记的网页 origin，仍须令牌验证。
            origin = self.headers.get("Origin")
            if (origin and origin not in origins) or not hmac.compare_digest(supplied, expected):
                self.respond(403, b'{"error":"forbidden"}')
                return
            if self.path != "/v1/snapshot":
                self.respond(404, b'{"error":"not_found"}')
                return
            try:
                data = snapshot_bytes(path)
            except (OSError, ValueError, TypeError):
                self.respond(503, b'{"error":"snapshot_unavailable"}')
                return
            self.respond(200, data)

        def do_OPTIONS(self):
            # 浏览器预检只返回允许的方法和请求头，不返回数据。
            if self.path != "/v1/snapshot" or self.headers.get("Origin") not in origins:
                self.respond(403, b'{"error":"forbidden"}')
                return
            if self.headers.get("Access-Control-Request-Method") != "GET":
                self.respond(405, b'{"error":"method_not_allowed"}')
                return
            headers = {x.strip().lower() for x in self.headers.get("Access-Control-Request-Headers", "").split(",") if x.strip()}
            if not headers <= {"authorization", "ngrok-skip-browser-warning"}:
                self.respond(403, b'{"error":"forbidden"}')
                return
            self.send_response(204)
            self.send_header("Access-Control-Allow-Origin", self.headers["Origin"])
            self.send_header("Access-Control-Allow-Methods", "GET")
            self.send_header("Access-Control-Allow-Headers", "Authorization, ngrok-skip-browser-warning")
            self.send_header("Vary", "Origin")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", "0")
            self.end_headers()

        def do_POST(self):
            self.respond(405, b'{"error":"method_not_allowed"}')

    # 不提供公网绑定参数，避免将私密健康数据暴露给互联网。
    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    print(f"本机只读接口： http://127.0.0.1:{port}/v1/snapshot", flush=True)
    print("令牌仅在 Termux 私有文件：" + str(TOKEN_FILE), flush=True)
    print("仅可通过自管 HTTPS 网关接入 API v3。令牌只填宿主原生密钥弹窗，绝不要写入 App 或上传送审。Ctrl+C 停止。", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


def main(argv=None):
    parser = argparse.ArgumentParser(description="小米运动健康 -> SullyOS 本地脱敏适配器")
    parser.add_argument("--state", help="原项目 state.json 路径；默认读取原项目配置")
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("configure", help="显式为新装采集端配置 file_only 及私有状态目录")
    export = sub.add_parser("export", help="输出最小化 JSON 快照")
    group = export.add_mutually_exclusive_group()
    group.add_argument("--clipboard", action="store_true", help="显式复制快照到安卓剪贴板")
    group.add_argument("--output", type=Path, help="写入指定文件（仅属主可读写的权限）")
    http = sub.add_parser("serve", help="仅本地联调：认证的回环 GET 服务，默认不启动")
    http.add_argument("--port", type=int, default=18766)
    http.add_argument("--allowed-origin", action="append", default=[], help="可选：精确允许的糯米机 HTTPS 网页 origin，默认拒绝跨域")
    args = parser.parse_args(argv)
    try:
        if args.command == "configure":
            configure()
            return 0
        path = snapshot_path(args.state)
        if args.command == "serve":
            if not 1024 <= args.port <= 65535:
                raise ValueError("端口须为 1024–65535")
            serve(path, args.port, args.allowed_origin)
            return 0
        data = snapshot_bytes(path)
        if args.clipboard:
            try:
                subprocess.run(["termux-clipboard-set"], input=data, check=True, timeout=15,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            except (OSError, subprocess.SubprocessError):
                print("复制失败：请确认 Termux:API 可用；也可不带 --clipboard 输出后手动复制。", file=sys.stderr)
                return 1
            print("已复制最小化快照；请立即到身体感知 App 粘贴，然后清除剪贴板。")
        elif args.output:
            private_write(args.output.expanduser(), data + b"\n")
            print("快照已写入指定文件，请不要公开发送。")
        else:
            sys.stdout.buffer.write(data + b"\n")
        return 0
    except (OSError, ValueError, TypeError, OverflowError) as exc:
        # JSON 文件可能含敏感数据，错误时不打印内容或堆栈。
        print("操作失败：" + (str(exc) if isinstance(exc, ValueError) and not isinstance(exc, (json.JSONDecodeError, UnicodeError)) else "请检查路径、格式或本地权限。"), file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
__SULLY_BRIDGE_021__
mv -f "$APP/sully_bridge.py.tmp" "$APP/sully_bridge.py"
chmod 600 "$APP/sully_bridge.py"
"$BASE/venv/bin/python" -m py_compile "$APP/sully_bridge.py"
{ printf '#!%s\n' "$(command -v bash)"; cat <<'__SULLY_LAUNCH_021__'
# sully-body one-click launcher v0.2.3
set -Eeuo pipefail
umask 077
BASE="$HOME/body-sense-bridge"
APP="$HOME/sully-body-sense-oneclick"
PY="$BASE/venv/bin/python"
BRIDGE="$APP/sully_bridge.py"
LOCK="$APP/run.lock"

msg() { printf '%s\n' "$*"; }
need() {
  [[ -x "$PY" && -f "$BASE/poll.py" && -f "$BASE/config.json" && -f "$BRIDGE" ]] || {
    msg '安装不完整，请重新下载并执行 sully-install.sh。'; return 1;
  }
}
# Guard against unexpectedly triggering another frontend/notification or sending data.
safe_mode() {
  "$PY" - "$BASE/config.json" <<'PYEOF'
import json, sys
try:
    c = json.load(open(sys.argv[1], encoding='utf-8'))
    assert c.get('wake_mode') == 'file_only'
    assert c.get('enable_local_notify_on_high') is False
    assert all(isinstance(c.get(k), dict) and c[k].get('enabled') is False for k in ('weather', 'notify_server', 'random_checkin'))
except Exception:
    print('当前采集端不是糯米机专用模式。请选择菜单 6，确认配置后再继续。')
    sys.exit(1)
PYEOF
}
not_running() {
  if [[ -f "$LOCK/pid" ]] && read -r old < "$LOCK/pid" && [[ "$old" =~ ^[0-9]+$ ]] && kill -0 "$old" 2>/dev/null; then
    msg '常驻服务已运行。请先返回对应 Termux 会话按 Ctrl+C 停止，再手动采集或配置。'; return 1
  fi
}
verify_snapshot() {
  if "$PY" "$BRIDGE" export >/dev/null; then
    msg '成功：健康快照格式已验证，未在屏幕打印真实数据。'
  else
    msg '暂未得到可用快照。确认小米运动健康已经同步后再试。'; return 1
  fi
}
copy_snapshot() {
  if command -v termux-clipboard-set >/dev/null && "$PY" "$BRIDGE" export --clipboard; then
    msg '打开糯米机 → 身体感知 → 导入小米健康快照，粘贴后保存；随后清除剪贴板。'
  else
    msg '剪贴板不可用（可能需要同来源 Termux:API App）。可用菜单 4 手动查看并复制。'
    return 1
  fi
}
login_sync() {
  need && not_running && safe_mode || return 1
  msg '请在小米官方账号页面自行确认登录。不要发出链接、验证码或密码。'
  "$PY" "$BASE/poll.py" login || { msg '登录未完成，请重试菜单 1。'; return 1; }
  "$PY" "$BASE/poll.py" doctor || msg '上游体检有提示；继续验证是否能同步。'
  "$PY" "$BASE/poll.py" once || { msg '同步失败，请检查上游提示。'; return 1; }
  verify_snapshot || return 1
  msg '如需导入离线版，选择菜单 3 复制快照。'
}
sync_once() {
  need && not_running && safe_mode || return 1
  "$PY" "$BASE/poll.py" once || { msg '同步失败。若授权失效，请用菜单 1。'; return 1; }
  verify_snapshot || return 1
  copy_snapshot
}
configure_mode() {
  need && not_running || return 1
  msg '此操作会备份原 config.json，改为私有目录、15 分钟同步及 file_only 模式，关闭额外通知、天气及随机问候。'
  msg '若原项目还用于其他前端，请不要切换。'
  read -r -p '请先停止原采集端。确认切换？[y/N] ' answer || return 1
  [[ "$answer" =~ ^[Yy]$ ]] || { msg '已取消，未修改原配置。'; return 0; }
  "$PY" "$BRIDGE" configure
}
start_service() (
  need && not_running && safe_mode || exit 1
  verify_snapshot || exit 1
  # Lock prevents duplicate services started by this launcher. Never remove another live lock.
  if ! mkdir "$LOCK" 2>/dev/null; then
    if [[ -f "$LOCK/pid" ]] && read -r pid < "$LOCK/pid" && [[ "$pid" =~ ^[0-9]+$ ]] && ! kill -0 "$pid" 2>/dev/null; then
      rm -f "$LOCK/pid"; rmdir "$LOCK" || exit 1; mkdir "$LOCK" || exit 1
    else
      msg '服务锁已存在，请先确认没有其他会话在运行。'; exit 1
    fi
  fi
  printf '%s\n' "$BASHPID" > "$LOCK/pid"
  P1=''; P2=''; WAKE=0
  cleanup() {
    trap - EXIT INT TERM HUP
    [[ -z "$P1" ]] || kill "$P1" 2>/dev/null || true
    [[ -z "$P2" ]] || kill "$P2" 2>/dev/null || true
    [[ -z "$P1" ]] || wait "$P1" 2>/dev/null || true
    [[ -z "$P2" ]] || wait "$P2" 2>/dev/null || true
    (( WAKE == 0 )) || termux-wake-unlock >/dev/null 2>&1 || true
    rm -f "$LOCK/pid"; rmdir "$LOCK" 2>/dev/null || true
    msg '已停止本地采集和桥接。'
  }
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  if command -v termux-wake-lock >/dev/null && termux-wake-lock; then WAKE=1; fi
  msg '已请求启动常驻采集及 127.0.0.1:18766 的只读桥接。Ctrl+C 停止；不会建立公网隧道。'
  "$PY" "$BRIDGE" serve & P1=$!
  "$PY" "$BASE/poll.py" run & P2=$!
  # Stop both if either fails instead of leaving one orphaned.
  if wait -n "$P1" "$P2"; then msg '有一个服务已结束。'; else msg '有一个服务停止或出错，请检查上方提示。'; exit 1; fi
)
show_snapshot() {
  need || return 1
  msg '下面会显示你自己的真实健康 JSON。不要截图、转发或上传到聊天。'
  read -r -p '确认在此设备查看？[y/N] ' a || return 1
  [[ "$a" =~ ^[Yy]$ ]] || return 0
  "$PY" "$BRIDGE" export
}
status() {
  need || return 1
  msg '=== 本机检查 ==='
  if safe_mode; then msg '专用模式：已启用'; else msg '专用模式：未启用'; fi
  verify_snapshot || true
  "$PY" - <<'PYEOF'
import urllib.request, urllib.error
try:
    with urllib.request.urlopen('http://127.0.0.1:18766/v1/snapshot', timeout=2) as r:
        print('警告：未经授权访问返回', r.status, '；请停止桥接并检查。')
except urllib.error.HTTPError as e:
    print('本地桥接：鉴权正常（403）' if e.code == 403 else f'本地桥接：HTTP {e.code}')
except (OSError, urllib.error.URLError):
    print('本地桥接：未启动（离线模式无需启动）')
PYEOF
  msg '公网接口 api.sanmaoshan.cc 尚需单独部署 Cloudflare Tunnel；此处不请求公网。'
}
menu() {
  while true; do
    printf '\n=== 身体感知 · 三猫山大王 ===\n1. 小米账号授权并首次同步\n2. 同步最新数据并复制\n3. 复制现有快照\n4. 手动查看快照\n5. 启动常驻采集和本地桥接（Ctrl+C 停止）\n6. 切换糯米机专用模式（备份原配置）\n7. 检查状态\n0. 退出\n'
    read -r -p '请选择：' choice || return 0
    case "$choice" in
      1) login_sync || true;; 2) sync_once || true;; 3) need && copy_snapshot || true;;
      4) show_snapshot || true;; 5) start_service || true;; 6) configure_mode || true;;
      7) status || true;; 0) return 0;; *) msg '请输入 0–7。';;
    esac
  done
}
case "${1:-menu}" in
 menu) menu;; login) login_sync;; sync) sync_once;; copy) need && copy_snapshot;; start) start_service;; status) status;; configure) configure_mode;;
 *) msg '用法：sully-body [login|sync|copy|start|status|configure]（默认打开菜单）'; exit 2;;
esac
__SULLY_LAUNCH_021__
} > "$APP/sully-body.tmp"
bash -n "$APP/sully-body.tmp"
chmod 700 "$APP/sully-body.tmp"
mv -f "$APP/sully-body.tmp" "$APP/sully-body"
# Copy rather than a symlink; executable is in Termux's private PATH.
cp "$APP/sully-body" "$LAUNCH.tmp"
chmod 700 "$LAUNCH.tmp"
mv -f "$LAUNCH.tmp" "$LAUNCH"
say '[3/4] 配置糯米机专用模式。'
if [[ "$NEW" == 1 ]]; then
  "$BASE/venv/bin/python" "$APP/sully_bridge.py" configure
else
  say '保留已有配置，不自动改变其他前端设置。若需要专用模式，在菜单中选 6。'
fi
say '[4/4] 安装完成！以后只需输入 sully-body 打开菜单。'
say '选择 1 完成小米账号授权及首次同步。以后选 2 同步并复制。'
say '联网版另需 Cloudflare Tunnel / 糯米机审核，未在此脚本中开启公网。'
if [[ -t 0 ]]; then
  "$LAUNCH"
fi
