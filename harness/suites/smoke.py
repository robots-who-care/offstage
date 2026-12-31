"""The smoke suite: the helper, the app and the MCP front door answer, with nothing on screen."""

V1_TOOLS = ["navigate", "read", "click", "dialog", "upload", "fill", "press", "wait", "evaluate", "fetch", "requests",
            "steps", "tabs", "screenshot", "console", "pdf", "sign_in", "fill_totp", "request_human", "close"]


def initialize(ctx):
    helper = ctx.helper(handshake=False)
    reply = helper.handshake()
    ctx.expect(reply and "result" in reply, f"initialize answered with {reply}")
    info = reply["result"].get("serverInfo", {})
    ctx.expect(info.get("name") == "offstage", f"serverInfo is {info}")
    ctx.expect(reply["result"].get("protocolVersion"), "no protocolVersion in the initialize result")


def tools_list(ctx):
    names = ctx.helper().list_tools()
    ctx.expect(names == V1_TOOLS, f"tools/list returned {names}")


def stub_ping(ctx):
    reply = ctx.helper().request("ping")
    ctx.expect(reply and reply.get("result") == {}, f"ping answered with {reply}")


CASES = {"initialize": initialize, "tools-list": tools_list, "stub-ping": stub_ping}

# How each case may run under harness/e2e.zsh --parallel (harness/e2e/scopes.py): "session-local" when it touches only
# the pages of the sessions it starts, "app-global: <why>" when it must run alone.
SCOPES = {"initialize": "session-local", "tools-list": "session-local", "stub-ping": "session-local"}
