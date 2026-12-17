import asyncio
import os
from http import HTTPStatus
import websockets

EMACS_HOST = "127.0.0.1"
EMACS_PORT = 9999
HTTP_PORT = 8080

HTML_PATH = os.path.join(os.path.dirname(__file__), "index.html")

async def handle_ws(ws):
    print("Browser WS connected")
    reader, writer = await asyncio.open_connection(EMACS_HOST, EMACS_PORT)
    writer.write(b"SYNC\n")
    await writer.drain()

    async def emacs_to_browser():
        try:
            while line := await reader.readline():
                decoded = line.decode("utf-8", errors="replace")
                print("Emacs -> Browser:", decoded[:80].strip())
                await ws.send(decoded)
        except Exception as e:
            print("emacs_to_browser error:", e)

    async def browser_to_emacs():
        try:
            async for msg in ws:
                print("Browser -> Emacs:", msg)
                writer.write((msg + "\n").encode("utf-8"))
                await writer.drain()
        except Exception as e:
            print("browser_to_emacs error:", e)

    await asyncio.gather(emacs_to_browser(), browser_to_emacs())
    writer.close()

async def process_request(path, request_headers):
    if request_headers.get("Upgrade", "").lower() != "websocket":
        with open(HTML_PATH, "rb") as f:
            body = f.read()
        return HTTPStatus.OK, [("Content-Type", "text/html; charset=utf-8")], body
    return None

async def main():
    async with websockets.serve(
        handle_ws, "127.0.0.1", HTTP_PORT, process_request=process_request
    ):
        print(f"Serving UI on http://127.0.0.1:{HTTP_PORT}")
        await asyncio.Future()

if __name__ == "__main__":
    asyncio.run(main())
