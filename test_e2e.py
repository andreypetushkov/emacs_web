import os
import socket
import subprocess
import time
import urllib.request
import pytest
from playwright.sync_api import sync_playwright

EMACS_PORT = 9999
HTTP_PORT = 8765
DAEMON_NAME = "emacs-web-test"


def wait_for_port(port: int, timeout: float = 10.0) -> None:
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                return
        except OSError:
            time.sleep(0.1)
    raise RuntimeError(f"Timed out waiting for port {port}")


@pytest.fixture(scope="session")
def emacs_web_stack():
    env = os.environ.copy()
    subprocess.run(
        ["emacsclient", "-s", DAEMON_NAME, "-e", "(kill-emacs)"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    time.sleep(0.2)

    subprocess.run(
        [
            "emacs",
            "-Q",
            f"--daemon={DAEMON_NAME}",
            "-l",
            "./emacs-web.el",
            "-f",
            "emacs-web-start",
        ],
        check=True,
        env=env,
        # Emacs daemon startup can leave inherited stdout/stderr descriptors
        # open, causing subprocess.run() to wait forever for EOF.
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    wait_for_port(EMACS_PORT)

    proxy_proc = subprocess.Popen(
        ["python3", "./proxy.py"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env={**env, "HTTP_PORT": "8765"},
    )
    wait_for_port(HTTP_PORT)
    urllib.request.urlopen(f"http://127.0.0.1:{HTTP_PORT}/", timeout=2).read()

    yield

    proxy_proc.terminate()
    try:
        proxy_proc.wait(timeout=3)
    except subprocess.TimeoutExpired:
        proxy_proc.kill()

    subprocess.run(
        ["emacsclient", "-s", DAEMON_NAME, "-e", "(kill-emacs)"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


@pytest.fixture()
def page(emacs_web_stack):
    # Reset Emacs frame to single clean *scratch* buffer before each test
    subprocess.run(
        [
            "emacsclient",
            "-s",
            DAEMON_NAME,
            "-e",
            "(progn (delete-other-windows) (switch-to-buffer \"*scratch*\") (erase-buffer) (setq emacs-web--prefix-arg nil emacs-web--pending-keys nil))",
        ],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    
    # Give Emacs time to process the reset command and draw content
    time.sleep(2.0)  # Increased from 1.0 to ensure render is ready
    
    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True)
        context = browser.new_context(viewport={"width": 1200, "height": 800})
        pg = context.new_page()
        
        # Try to connect and wait for render with extensive debugging
        pg.goto(f"http://127.0.0.1:{HTTP_PORT}/")
        
        print(f"DEBUG: After goto, waiting for cursor elements...", flush=True)
        pg.wait_for_timeout(5000)
        
        # Check if page has loaded by looking at echo area or any element
        try:
            echo_content = pg.locator("#echo").first.inner_text()
            print(f"DEBUG: Echo area contains: {repr(echo_content[:50])}", flush=True)
        except Exception as e:
            print(f"DEBUG: Error reading echo: {e}", flush=True)
        
        cursors = pg.query_selector_all(".cursor")
        print(f"DEBUG: Cursor count after 5s wait: {len(cursors)}", flush=True)
        
        # If no cursors, try waiting more and checking if we receive messages
        if len(cursors) == 0:
            print("DEBUG: No cursors yet, waiting additional time...", flush=True)
            
            # Try to manually trigger a render by visiting the page again (edge case but worth trying)
            pg.wait_for_timeout(3000)
            cursors = pg.query_selector_all(".cursor")
            print(f"DEBUG: Cursor count after 3s more wait: {len(cursors)}", flush=True)
            
            if len(cursors) == 0:
                # Last resort: wait for the element with explicit error message
                try:
                    pg.wait_for_selector(".cursor", timeout=15000)
                    print("DEBUG: Cursor found after long wait!", flush=True)
                except Exception as e2:
                    print(f"DEBUG: Final timeout error: {e2}", flush=True)
        
        pg.wait_for_selector(".emacs-pane .pane-screen .cursor", timeout=30000)
        yield pg
        browser.close()


def test_typing_digits_and_no_duplication(page):
    page.keyboard.type("hello 12345-67890")
    page.keyboard.press("Enter")
    page.keyboard.type("second line")
    page.wait_for_timeout(150)

    text = page.locator(".pane-screen").first.inner_text()
    assert "hello 12345-67890" in text
    assert "hheelllloo" not in text
    assert "second line" in text


def test_input_waits_for_complete_tcp_line(page):
    # Emacs process filters may receive one protocol line in multiple chunks.
    # Simulate a delayed newline and verify the partial chord isn't executed.
    subprocess.run(
        [
            "emacsclient",
            "-s",
            DAEMON_NAME,
            "-e",
            '(emacs-web--handle-input emacs-web--client "x")',
        ],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    page.wait_for_timeout(100)
    assert "x" not in page.locator(".pane-screen").first.inner_text()

    subprocess.run(
        [
            "emacsclient",
            "-s",
            DAEMON_NAME,
            "-e",
            '(emacs-web--handle-input emacs-web--client "\\n")',
        ],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    page.wait_for_timeout(100)
    assert "x" in page.locator(".pane-screen").first.inner_text()


def test_second_tcp_client_cannot_steal_active_session(page):
    with socket.create_connection(("127.0.0.1", EMACS_PORT), timeout=1) as client:
        client.sendall(b"C-u\n")
        client.settimeout(1)
        assert client.recv(1) == b""

    prefix_state = subprocess.check_output(
        ["emacsclient", "-s", DAEMON_NAME, "-e", "emacs-web--prefix-arg"],
        text=True,
    )
    assert prefix_state.strip() == "nil"


def test_theme_changes_clear_cached_face_styles(page):
    cache_size = subprocess.check_output(
        [
            "emacsclient",
            "-s",
            DAEMON_NAME,
            "-e",
            "(progn (puthash 'review-probe t emacs-web--face-cache) "
            "(enable-theme (car custom-enabled-themes)) "
            "(hash-table-count emacs-web--face-cache))",
        ],
        text=True,
    )
    assert cache_size.strip() == "0"


def test_function_keys_f1_through_f12(page):
    for number in range(1, 13):
        subprocess.run(
            [
                "emacsclient",
                "-s",
                DAEMON_NAME,
                "-e",
                f'(global-set-key (kbd "<f{number}>") '
                f'(lambda () (interactive) (insert "[F{number}]")))',
            ],
            check=True,
            stdout=subprocess.DEVNULL,
        )
        page.keyboard.press(f"F{number}")

    page.wait_for_timeout(150)
    text = page.locator(".pane-screen").first.inner_text()
    for number in range(1, 13):
        assert f"[F{number}]" in text


def test_alt_letter_uses_physical_key_when_alt_changes_character(page):
    mapped = page.evaluate(
        "toEmacsKbd(new KeyboardEvent('keydown', "
        "{key: '≈', code: 'KeyX', altKey: true}))"
    )
    assert mapped == "M-x"


def test_alt_digit_prefix_and_shifted_alt_digit_mapping(page):
    mappings = page.evaluate(
        "JSON.stringify(["
        "toEmacsKbd(new KeyboardEvent('keydown', "
        "{key: '¡', code: 'Digit1', altKey: true})),"
        "toEmacsKbd(new KeyboardEvent('keydown', "
        "{key: '!', code: 'Digit1', altKey: true, shiftKey: true}))])"
    )
    assert mappings == '["M-1","M-!"]'

    subprocess.run(
        [
            "emacsclient",
            "-s",
            DAEMON_NAME,
            "-e",
            "(progn (setq emacs-web-test-alt-digit nil) "
            "(global-set-key (kbd \"M-2\") "
            "(lambda () (interactive) (setq emacs-web-test-alt-digit t))))",
        ],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    page.keyboard.press("Alt+2")
    mapped_command_ran = subprocess.check_output(
        [
            "emacsclient",
            "-s",
            DAEMON_NAME,
            "-e",
            "emacs-web-test-alt-digit",
        ],
        text=True,
    )
    assert mapped_command_ran.strip() == "t"


def test_universal_argument_prefix(page):
    for i in range(1, 12):
        page.keyboard.type(f"line {i}")
        page.keyboard.press("Enter")

    # Jump to top of buffer (M-<)
    page.keyboard.press("Alt+Shift+<")
    page.wait_for_timeout(100)

    # C-u 5 C-n should move down 5 lines to "line 6"
    page.keyboard.press("Control+u")
    page.wait_for_timeout(80)
    assert "C-u" in page.locator("#echo").inner_text()

    page.keyboard.press("5")
    page.wait_for_timeout(80)
    assert "C-u 5-" in page.locator("#echo").inner_text()

    page.keyboard.press("Control+n")
    page.keyboard.type(">>")
    page.wait_for_timeout(150)

    text = page.locator(".pane-screen").first.inner_text()
    assert ">>line 6" in text


def test_minus_is_insertable_in_mx_with_prefix_state(page):
    page.keyboard.press("Alt+x")
    page.wait_for_timeout(100)
    page.keyboard.press("Control+u")
    page.keyboard.type("-")
    page.wait_for_timeout(100)

    command_name = subprocess.check_output(
        [
            "emacsclient",
            "-s",
            DAEMON_NAME,
            "-e",
            "(with-current-buffer (window-buffer (active-minibuffer-window)) "
            "(buffer-substring-no-properties (minibuffer-prompt-end) (point-max)))",
        ],
        text=True,
    )
    assert command_name.strip() == '"-"'
    page.keyboard.press("Control+g")
    page.wait_for_timeout(100)


def test_large_file_prompt_accepts_literal_choice(page, tmp_path):
    large_file = tmp_path / "large-for-emacs-web-test.txt"
    large_file.write_text("literal visit confirmation\n")
    subprocess.run(
        [
            "emacsclient",
            "-s",
            DAEMON_NAME,
            "-e",
            f'(progn (setq-default large-file-warning-threshold 1) '
            f'(with-current-buffer (window-buffer (selected-window)) '
            f'(setq default-directory "{large_file.parent}/")))',
        ],
        check=True,
        stdout=subprocess.DEVNULL,
    )

    page.keyboard.press("Control+x")
    page.keyboard.press("Control+f")
    page.keyboard.type(large_file.name)
    page.keyboard.press("Enter")
    page.wait_for_timeout(150)
    prompt_text = page.locator("#echo").inner_text().lower()
    assert "literally" in prompt_text
    page.keyboard.press("l")
    page.wait_for_timeout(200)
    literal_state = subprocess.check_output(
        [
            "emacsclient",
            "-s",
            DAEMON_NAME,
            "-e",
            f'(let ((buffer (find-buffer-visiting "{large_file}"))) '
            "(and buffer (with-current-buffer buffer find-file-literally)))",
        ],
        text=True,
    )
    assert literal_state.strip() == "t"


def test_list_packages_keeps_bridge_responsive(page):
    # Users may disable package-menu-async in their init file. The web bridge
    # must keep archive refresh asynchronous so the input filter stays live.
    subprocess.run(
        [
            "emacsclient",
            "-s",
            DAEMON_NAME,
            "-e",
            "(progn (setq package-menu-async nil "
            "emacs-web-test-refresh-async nil) "
            "(advice-add 'package-refresh-contents :before "
            "(lambda (&optional async) "
            "(setq emacs-web-test-refresh-async async))))",
        ],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    page.keyboard.press("Alt+x")
    page.keyboard.type("list-packages")
    page.keyboard.press("Enter")
    page.wait_for_timeout(500)

    refresh_async = subprocess.check_output(
        [
            "emacsclient",
            "-s",
            DAEMON_NAME,
            "-e",
            "emacs-web-test-refresh-async",
        ],
        text=True,
    )
    assert refresh_async.strip() == "t"

    # Exercise a normal command in Package Menu without opening a minibuffer.
    page.keyboard.press("Control+n")
    page.wait_for_timeout(100)
    last_command = subprocess.check_output(
        [
            "emacsclient",
            "-s",
            DAEMON_NAME,
            "-e",
            "last-command",
        ],
        text=True,
    )
    assert last_command.strip() == "next-line"


def test_isearch_from_point_and_cancel(page):
    page.keyboard.type("alpha first")
    page.keyboard.press("Enter")
    page.keyboard.type("beta target")
    page.keyboard.press("Enter")
    page.keyboard.type("gamma second")
    page.keyboard.press("Enter")
    page.keyboard.type("alpha third")

    # Move up to line 2 ("beta target")
    page.keyboard.press("Control+p")
    page.keyboard.press("Control+p")
    page.keyboard.press("Control+a")
    page.wait_for_timeout(100)

    # C-s "alpha" should find "alpha third" (forward from point, NOT "alpha first")
    page.keyboard.press("Control+s")
    page.keyboard.type("alpha")
    page.wait_for_timeout(150)
    assert "I-search" in page.locator("#echo").inner_text()

    # Enter exits isearch at the end of the match ("alpha" in "alpha third")
    page.keyboard.press("Enter")
    page.keyboard.type("!")
    page.wait_for_timeout(150)

    text = page.locator(".pane-screen").first.inner_text()
    assert "alpha! third" in text
    assert "alpha! first" not in text


def test_window_splits_and_focus(page):
    assert page.locator(".emacs-pane").count() == 1

    # Split vertically (C-x 2) and horizontally (C-x 3)
    page.keyboard.press("Control+x")
    page.keyboard.press("2")
    page.wait_for_timeout(150)
    assert page.locator(".emacs-pane").count() == 2

    page.keyboard.press("Control+x")
    page.keyboard.press("3")
    page.wait_for_timeout(150)
    assert page.locator(".emacs-pane").count() == 3
    assert page.locator(".emacs-pane.inactive").count() == 2

    # Switch focus with C-x o
    page.keyboard.press("Control+x")
    page.keyboard.press("o")
    page.wait_for_timeout(150)
    assert page.locator(".emacs-pane.inactive").count() == 2

    # Collapse back to 1 window (C-x 1)
    page.keyboard.press("Control+x")
    page.keyboard.press("1")
    page.wait_for_timeout(150)
    assert page.locator(".emacs-pane").count() == 1


def test_kill_ring_and_yank(page):
    page.keyboard.type("copy_me_please")
    page.keyboard.press("Control+a")
    page.keyboard.press("Control+Space")
    page.keyboard.press("Control+e")
    page.keyboard.press("Alt+w")
    page.wait_for_timeout(100)

    page.keyboard.press("Enter")
    page.keyboard.press("Control+y")
    page.wait_for_timeout(150)

    lines = page.locator(".pane-screen").first.inner_text().splitlines()
    assert sum(1 for ln in lines if "copy_me_please" in ln) >= 2


def test_ansi_term_char_mode_and_clear(page):
    page.keyboard.press("Alt+x")
    page.keyboard.type("ansi-term")
    page.keyboard.press("Enter")
    page.wait_for_timeout(150)
    # Accept default /bin/bash prompt
    page.keyboard.press("Enter")
    page.wait_for_timeout(600)

    page.keyboard.type("echo TERM_E2E_OK")
    page.keyboard.press("Enter")
    page.wait_for_timeout(300)

    screen_text = page.locator(".pane-screen").first.inner_text()
    assert "TERM_E2E_OK" in screen_text

    page.keyboard.type("clear")
    page.keyboard.press("Enter")
    page.wait_for_timeout(300)

    cleared_text = page.locator(".pane-screen").first.inner_text()
    assert "TERM_E2E_OK" not in cleared_text
