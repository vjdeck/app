#!/usr/bin/env python3
"""Drives a page in the copy's Web Browser over the DevTools protocol.

    devtools.py <port> <url substring> open <url>            go to another page in the same tab
    devtools.py <port> <url substring> video [timeout]       wait until the page's <video> has loaded its metadata
    devtools.py <port> <url substring> seek <seconds> play|pause
    devtools.py <port> <url substring> hover <css selector> [x fraction] [y fraction]

The copy is launched with --remote-debugging-port, so this talks to it over the DevTools
protocol. `seek` sets the video's position, so the script does not wait for playback to
reach the frame it wants. `hover` uses Input.dispatchMouseEvent, which moves the page's
own mouse pointer: the real cursor does not move and no other app gets input. It shows
YouTube's player controls, which only appear while the mouse is over the player.
"""
import base64
import json
import os
import socket
import struct
import sys
import time
import urllib.request


class PageGone(Exception):
    """The page navigated or closed under a call; connecting again usually works."""


class DevTools:
    def __init__(self, ws_url):
        host_port, path = ws_url.removeprefix('ws://').split('/', 1)
        host, port = host_port.split(':')
        self.sock = socket.create_connection((host, int(port)), timeout=10)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall((f'GET /{path} HTTP/1.1\r\nHost: {host_port}\r\nUpgrade: websocket\r\n'
                           f'Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\n'
                           'Sec-WebSocket-Version: 13\r\n\r\n').encode())
        head = b''
        while b'\r\n\r\n' not in head:
            head += self.sock.recv(1)
        if b' 101 ' not in head.split(b'\r\n', 1)[0]:
            raise SystemExit(f'DevTools refused the connection: {head[:80]!r}')
        self.next_id = 0

    def _recv_exact(self, n):
        data = b''
        while len(data) < n:
            chunk = self.sock.recv(n - len(data))
            if not chunk:
                raise PageGone('DevTools closed the connection')
            data += chunk
        return data

    def _recv_message(self):
        message = b''
        while True:
            b0, b1 = self._recv_exact(2)
            length = b1 & 0x7F
            if length == 126:
                length = struct.unpack('>H', self._recv_exact(2))[0]
            elif length == 127:
                length = struct.unpack('>Q', self._recv_exact(8))[0]
            message += self._recv_exact(length)
            if b0 & 0x80:
                return message

    def call(self, method, **params):
        self.next_id += 1
        payload = json.dumps({'id': self.next_id, 'method': method, 'params': params}).encode()
        mask = os.urandom(4)
        n = len(payload)
        header = bytes([0x81]) + (bytes([0x80 | n]) if n < 126 else
                                  bytes([0x80 | 126]) + struct.pack('>H', n))
        self.sock.sendall(header + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))
        while True:
            reply = json.loads(self._recv_message())
            if reply.get('id') == self.next_id:
                if 'error' in reply:
                    raise PageGone(f'{method}: {reply["error"]}')
                return reply.get('result', {})


def connect(port, url_part):
    pages = []
    for _ in range(40):
        try:
            with urllib.request.urlopen(f'http://127.0.0.1:{port}/json', timeout=3) as r:
                pages = [p for p in json.load(r) if p.get('type') == 'page' and url_part in p.get('url', '')]
        except OSError:
            pass
        if pages:
            break
        time.sleep(0.25)
    if not pages:
        raise SystemExit(f'no page with {url_part!r} on DevTools port {port}')
    return DevTools(pages[0]['webSocketDebuggerUrl'])


def evaluate(tools, expression):
    reply = tools.call('Runtime.evaluate', returnByValue=True, awaitPromise=True,
                       expression=expression)
    if 'exceptionDetails' in reply:
        raise SystemExit(f'the page threw: {reply["exceptionDetails"].get("exception", {}).get("description")}')
    return reply['result'].get('value')


VIDEO_READY = '''(() => {
    const v = document.querySelector("video");
    return !!v && v.readyState >= 1 && v.duration > 0;
})()'''

# Resolves once the video has the new frame, so the caller can capture right away.
SEEK = '''new Promise(done => {
    const v = document.querySelector("video");
    if (!v) return done(false);
    v.addEventListener("seeked", () => done(true), { once: true });
    setTimeout(() => done(false), 10000);
    %s;
    v.currentTime = %f;
})'''

RECT = '''(() => {
    const e = document.querySelector(%s);
    if (!e) return null;
    const r = e.getBoundingClientRect();
    return [r.x, r.y, r.width, r.height];
})()'''


def run(port, url_part, command, args):
    tools = connect(port, url_part)
    if command == 'open':
        tools.call('Page.navigate', url=args[0])
    elif command == 'video':
        deadline = time.time() + (float(args[0]) if args else 60)
        while not evaluate(tools, VIDEO_READY):
            if time.time() > deadline:
                raise SystemExit('the page video never became ready')
            time.sleep(0.2)
    elif command == 'seek':
        seconds, state = float(args[0]), args[1]
        # Right after the page loads YouTube may still swap the player's source, which can
        # drop a seek, so try a few times.
        for _ in range(10):
            if evaluate(tools, SEEK % ('v.pause()' if state == 'pause' else 'v.play()', seconds)):
                break
            time.sleep(0.5)
        else:
            raise SystemExit(f'seeking to {seconds} failed')
    elif command == 'hover':
        fx = float(args[1]) if len(args) > 1 else 0.5
        fy = float(args[2]) if len(args) > 2 else 0.5
        rect = evaluate(tools, RECT % json.dumps(args[0]))
        if not rect:
            raise SystemExit(f'no element matches {args[0]!r}')
        x, y, w, h = rect
        # Two moves, so the page sees the pointer enter and then move inside the element.
        for f in (0.9, 1.0):
            tools.call('Input.dispatchMouseEvent', type='mouseMoved',
                       x=x + w * fx * f, y=y + h * fy * f)
            time.sleep(0.15)
    else:
        raise SystemExit(f'unknown command {command}')


def main():
    port, url_part, command, *args = sys.argv[1:]
    # YouTube sometimes navigates once more while it loads, which ends the session.
    for attempt in range(5):
        try:
            return run(port, url_part, command, args)
        except (PageGone, OSError) as error:
            if attempt == 4:
                raise SystemExit(str(error))
            time.sleep(1)


if __name__ == '__main__':
    main()
