import sys
import requests

CMD_PORT = 8769
cmd = sys.argv[1] if len(sys.argv) > 1 else ""


def send(payload):
    try:
        r = requests.post(f"http://127.0.0.1:{CMD_PORT}/cmd", json=payload, timeout=2)
        print("SENT", payload, "->", r.status_code)
    except Exception as e:
        print("SEND ERR:", e)


if cmd in ("toggle", "next", "prev", "like", "dislike"):
    send({"cmd": cmd})
elif cmd == "seek":
    percent = sys.argv[2] if len(sys.argv) > 2 else "0"
    send({"cmd": "seek", "percent": percent})
elif cmd == "volume":
    value = sys.argv[2] if len(sys.argv) > 2 else "50"
    send({"cmd": "volume", "value": value})
else:
    print("UNKNOWN CMD:", cmd)