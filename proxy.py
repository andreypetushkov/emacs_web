import asyncio
import os
from http import HTTPStatus
import websockets

EMACS_HOST = "127.0.0.1"
EMACS_PORT = 9999
HTTP_PORT = int(os.environ.get("HTTP_PORT", "8080"))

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

    tasks = [
        asyncio.create_task(emacs_to_browser()),
        asyncio.create_task(browser_to_emacs()),
    ]
    try:
        await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
    finally:
        for task in tasks:
            if not task.done():
                task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
    writer.close()
    await writer.wait_closed()

if int(websockets.__version__.split(".", 1)[0]) >= 14:
    # websockets 14+ uses the new asyncio API, which expects a Response object
    # and passes the connection and Request instead of path and headers.
    from websockets.datastructures import Headers
    from websockets.http11 import Response

    async def process_request(connection, request):
        if request.headers.get("Upgrade", "").lower() != "websocket":
            with open(HTML_PATH, "rb") as f:
                body = f.read()
            return Response(
                HTTPStatus.OK,
                "OK",
                Headers([("Content-Type", "text/html; charset=utf-8")]),
                body,
            )
        return None
else:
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
