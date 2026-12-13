#!/usr/bin/env python3
"""UniXNU-fuxi 进度推送到 QQ 官方机器人（单聊）。

凭据只从环境变量读取，设计为在 GitHub Actions 中由 Secrets 注入：
  QQ_APP_ID, QQ_APP_SECRET, QQ_USER_OPENID（send 模式需要）
不要把真实凭据写进代码、仓库或日志。

用法：
  python3 qq_notify.py send "进度文本"      # 主动推送一条单聊消息
  python3 qq_notify.py listen [秒数]        # 监听私聊，用户发任意消息后
                                            # 机器人回复其 user_openid（绑定用）
  python3 qq_notify.py send --dry-run "x"   # 只打印将要发送的请求体（不联网）
"""
import json
import os
import sys
import time
import urllib.request

TOKEN_URL = "https://bots.qq.com/app/getAppAccessToken"
API_BASE = os.environ.get("QQ_API_BASE", "https://api.sgroup.qq.com").rstrip("/")
INTENTS_GROUP_AND_C2C = 1 << 25


def _post_json(url, payload, headers=None, timeout=30):
    req = urllib.request.Request(
        url,
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={"Content-Type": "application/json", **(headers or {})},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8") or "{}")


def _get_json(url, headers=None, timeout=30):
    req = urllib.request.Request(url, headers=headers or {}, method="GET")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8") or "{}")


def get_access_token(app_id, app_secret):
    data = _post_json(TOKEN_URL, {"appId": app_id, "clientSecret": app_secret})
    token = data.get("access_token")
    if not token:
        raise RuntimeError(f"获取 access_token 失败: code={data.get('code')} message={data.get('message')}")
    return token


def send_c2c(token, openid, content, msg_id=None):
    body = {"content": content, "msg_type": 0, "msg_seq": int(time.time()) % 100000}
    if msg_id:
        body["msg_id"] = msg_id
    data = _post_json(
        f"{API_BASE}/v2/users/{openid}/messages",
        body,
        headers={"Authorization": f"QQBot {token}"},
    )
    if data.get("code") not in (None, 0) and not data.get("id"):
        raise RuntimeError(f"发送失败: code={data.get('code')} message={data.get('message')}")
    return data


def cmd_send(args):
    dry_run = "--dry-run" in args
    args = [a for a in args if a != "--dry-run"]
    if not args:
        print("用法: qq_notify.py send [--dry-run] \"文本\"", file=sys.stderr)
        return 2
    content = " ".join(args)[:4000]
    if dry_run:
        print(json.dumps({"content": content, "msg_type": 0}, ensure_ascii=False))
        return 0
    app_id = os.environ["QQ_APP_ID"]
    app_secret = os.environ["QQ_APP_SECRET"]
    openid = os.environ["QQ_USER_OPENID"]
    token = get_access_token(app_id, app_secret)
    result = send_c2c(token, openid, content)
    print(f"已发送, message_id={result.get('id')}")
    return 0


def cmd_listen(args):
    """监听单聊事件；收到消息后回复发送者的 user_openid，供绑定 Secret。

    openid 只通过 QQ 私聊回复给用户本人，不打印到日志。
    需要 websockets 包（GitHub Actions 中 pip install websockets）。
    """
    import asyncio

    import websockets

    timeout = int(args[0]) if args else 600
    app_id = os.environ["QQ_APP_ID"]
    app_secret = os.environ["QQ_APP_SECRET"]

    async def run():
        token = get_access_token(app_id, app_secret)
        gateway = _get_json(f"{API_BASE}/gateway", headers={"Authorization": f"QQBot {token}"})
        url = gateway.get("url")
        if not url:
            raise RuntimeError(f"获取网关地址失败: {gateway}")
        deadline = time.time() + timeout
        async with websockets.connect(url) as ws:
            seq = None
            heartbeat_interval = None
            last_beat = 0.0
            while time.time() < deadline:
                try:
                    raw = await asyncio.wait_for(ws.recv(), timeout=5)
                except asyncio.TimeoutError:
                    raw = None
                if heartbeat_interval and time.time() - last_beat >= heartbeat_interval:
                    await ws.send(json.dumps({"op": 1, "d": seq}))
                    last_beat = time.time()
                if raw is None:
                    continue
                payload = json.loads(raw)
                op = payload.get("op")
                if payload.get("s") is not None:
                    seq = payload["s"]
                if op == 10:  # Hello
                    heartbeat_interval = payload["d"]["heartbeat_interval"] / 1000.0
                    await ws.send(json.dumps({
                        "op": 2,
                        "d": {
                            "token": f"QQBot {token}",
                            "intents": INTENTS_GROUP_AND_C2C,
                            "shard": [0, 1],
                            "properties": {"$os": "linux", "$browser": "qq_notify", "$device": "qq_notify"},
                        },
                    }))
                    last_beat = time.time()
                    print("已连接 QQ 网关，等待用户私聊机器人任意一句话…", flush=True)
                elif op == 0 and payload.get("t") == "C2C_MESSAGE_CREATE":
                    data = payload.get("d") or {}
                    openid = (data.get("author") or {}).get("user_openid")
                    msg_id = data.get("id")
                    if openid:
                        reply = (
                            "绑定成功 ✅\n"
                            "你的 user_openid 是（长按复制）：\n"
                            f"{openid}\n"
                            "把它存为 GitHub Secret：QQ_USER_OPENID，之后进度就会主动推送到这里。"
                        )
                        send_c2c(token, openid, reply, msg_id=msg_id)
                        print("已收到私聊并回复 openid，绑定流程完成。", flush=True)
                        return 0
            print("监听超时，未收到私聊。", file=sys.stderr)
            return 1

    return asyncio.run(run())


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "send":
        return cmd_send(args)
    if cmd == "listen":
        return cmd_listen(args)
    print(f"未知命令: {cmd}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
